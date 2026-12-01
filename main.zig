const std = @import("std");
const win = @import("win");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const allocator = std.heap.page_allocator;
const restart_button = 100;
const refresh_button = 101;
var native_error: u32 = 0;

extern "wintrust" fn WTHelperProvDataFromStateData(state: win.HANDLE) callconv(.winapi) ?*anyopaque;
extern "wintrust" fn WTHelperGetProvSignerFromChain(provider: *anyopaque, signer_index: u32, counter_signer: win.BOOL, counter_index: u32) callconv(.winapi) ?*anyopaque;
extern "wintrust" fn WTHelperGetProvCertFromChain(signer: *anyopaque, index: u32) callconv(.winapi) ?*win.CRYPT_PROVIDER_CERT;
extern "comctl32" fn TaskDialogIndirect(configuration: *const DialogConfiguration, button: ?*c_int, radio: ?*c_int, verification: ?*win.BOOL) callconv(.winapi) win.HRESULT;

const DialogButton = extern struct {
    nButtonID: c_int align(1),
    pszButtonText: [*c]const u16 align(1),
};
const DialogConfiguration = extern struct {
    cbSize: u32 align(1),
    hwndParent: win.HWND align(1),
    hInstance: win.HINSTANCE align(1),
    dwFlags: u32 align(1),
    dwCommonButtons: u32 align(1),
    pszWindowTitle: [*c]const u16 align(1),
    mainIcon: ?*anyopaque align(1),
    pszMainInstruction: [*c]const u16 align(1),
    pszContent: [*c]const u16 align(1),
    cButtons: u32 align(1),
    pButtons: [*c]const DialogButton align(1),
    nDefaultButton: c_int align(1),
    cRadioButtons: u32 align(1),
    pRadioButtons: [*c]const DialogButton align(1),
    nDefaultRadioButton: c_int align(1),
    pszVerificationText: [*c]const u16 align(1),
    pszExpandedInformation: [*c]const u16 align(1),
    pszExpandedControlText: [*c]const u16 align(1),
    pszCollapsedControlText: [*c]const u16 align(1),
    footerIcon: ?*anyopaque align(1),
    pszFooter: [*c]const u16 align(1),
    pfCallback: win.PFTASKDIALOGCALLBACK align(1),
    lpCallbackData: win.LONG_PTR align(1),
    cxWidth: u32 align(1),
};

pub fn main() void {
    const inspect = inspectRequested() catch |failure| {
        showError(null, failure);
        win.ExitProcess(1);
    };
    run(inspect) catch |failure| {
        if (inspect) {
            printInspectionError(failure) catch |output_error| std.debug.panic("{s}", .{@errorName(output_error)});
        } else {
            showError(null, failure);
        }
        win.ExitProcess(1);
    };
}

const Counts = struct { entries: u64, lights: u64 };
const CountResult = union(enum) {
    available: Counts,
    unsupported,
    failed: struct { failure: anyerror, code: u32 },
};
const ProcessIdentity = struct { pid: u32, parent: u32 };
const ListNode = extern struct {
    forward: usize,
    backward: usize,
    visual: usize,
    lights_begin: usize,
    lights_end: usize,
    lights_capacity: usize,
    flags: [4]u8,
};
const Target = struct {
    handle: win.HANDLE,
    identity: ProcessIdentity,
    creation: u64,
    cpu_ticks: u64,
    sampled_ms: u64,
    cpu_percent: ?f64 = null,
    private_bytes: usize = 0,
    working_bytes: usize = 0,
    counts: CountResult = .unsupported,

    fn close(target: *Target) void {
        std.debug.assert(win.CloseHandle(target.handle) != 0);
    }

    fn sample(target: *Target) !void {
        const times = try processTimes(target.handle);
        if (times.creation != target.creation) return error.ProcessIdentityChanged;
        const timestamp_ms = win.GetTickCount64();
        if (timestamp_ms > target.sampled_ms) {
            const elapsed: f64 = @floatFromInt(timestamp_ms - target.sampled_ms);
            const ticks: f64 = @floatFromInt(times.cpu - target.cpu_ticks);
            const processors: f64 = @floatFromInt(win.GetActiveProcessorCount(0xffff));
            target.cpu_percent = ticks / (elapsed * 100.0 * processors);
        }
        target.cpu_ticks = times.cpu;
        target.sampled_ms = timestamp_ms;
        var memory = std.mem.zeroes(win.PROCESS_MEMORY_COUNTERS_EX);
        memory.cb = @sizeOf(win.PROCESS_MEMORY_COUNTERS_EX);
        try checked(win.GetProcessMemoryInfo(target.handle, @ptrCast(&memory), memory.cb));
        target.private_bytes = memory.PrivateUsage;
        target.working_bytes = memory.WorkingSetSize;
        target.counts = if (readCounts(target.handle)) |counts|
            .{ .available = counts }
        else |failure| switch (failure) {
            error.UnsupportedDwmLayout => .unsupported,
            else => .{ .failed = .{ .failure = failure, .code = native_error } },
        };
    }
};

const Application = struct {
    target: Target,
    session: u32,
    dialog: win.HWND = null,
    modal: bool = false,
    paused: bool = false,
    updated_ms: u64 = 0,
    content: [4096:0]u16 = @splat(0),
    status: [1024:0]u16 = @splat(0),

    fn refresh(application: *Application) !void {
        const process_state = win.WaitForSingleObject(application.target.handle, 0);
        if (process_state == win.WAIT_FAILED) return winError();
        if (process_state == win.WAIT_OBJECT_0) {
            const replacement = try openTarget(application.session);
            application.target.close();
            application.target = replacement;
        }
        try application.target.sample();
        var cpu_buffer: [64]u8 = undefined;
        const cpu_text = if (application.target.cpu_percent) |cpu|
            try std.fmt.bufPrint(&cpu_buffer, "{d:.2}%（整机）", .{cpu})
        else
            "采样中…";
        var count_buffer: [512]u8 = undefined;
        const count_text = switch (application.target.counts) {
            .available => |counts| try std.fmt.bufPrint(
                &count_buffer,
                "预遍历条目：{d}\n光照对象：{d}",
                .{ counts.entries, counts.lights },
            ),
            .unsupported => "光照计数：当前 DWM 版本未适配\n仍可查看 CPU、内存并手动重启。",
            .failed => |problem| try std.fmt.bufPrint(
                &count_buffer,
                "光照计数：读取失败（{s}，错误码 {d}）",
                .{ @errorName(problem.failure), problem.code },
            ),
        };
        var text_buffer: [4096]u8 = undefined;
        const text = try std.fmt.bufPrint(
            &text_buffer,
            "DWM 进程：{d}    登录会话：{d}\nCPU：{s}\n私有内存：{d:.1} MiB    工作集：{d:.1} MiB\n{s}\n\n每 2 秒刷新；仅在确认后重启当前会话的 DWM。\n重启时屏幕会短暂闪黑，远程画面可能中断。请先保存工作。",
            .{
                application.target.identity.pid,
                application.session,
                cpu_text,
                @as(f64, @floatFromInt(application.target.private_bytes)) / 1048576.0,
                @as(f64, @floatFromInt(application.target.working_bytes)) / 1048576.0,
                count_text,
            },
        );
        try setWide(&application.content, text);
        application.updated_ms = win.GetTickCount64();
        application.paused = false;
        if (application.dialog != null) {
            _ = win.SendMessageW(application.dialog, win.TDM_SET_ELEMENT_TEXT, win.TDE_CONTENT, @intCast(@intFromPtr(&application.content)));
        }
    }

    fn setStatus(application: *Application, text: []const u8) !void {
        try setWide(&application.status, text);
        if (application.dialog != null) {
            _ = win.SendMessageW(application.dialog, win.TDM_SET_ELEMENT_TEXT, win.TDE_FOOTER, @intCast(@intFromPtr(&application.status)));
        }
    }

    fn restart(application: *Application) !void {
        const old_pid = application.target.identity.pid;
        const process = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION | win.PROCESS_TERMINATE | win.SYNCHRONIZE, 0, old_pid);
        if (process == null) return winError();
        defer std.debug.assert(win.CloseHandle(process) != 0);
        const times = try processTimes(process);
        if (times.creation != application.target.creation) return error.ProcessIdentityChanged;
        try validateIdentity(process, application.target.identity, application.session);
        var critical: win.BOOL = 0;
        try checked(win.IsProcessCritical(process, &critical));
        if (critical != 0) return error.CriticalProcess;
        try checked(win.TerminateProcess(process, 0));
        const stopped = win.WaitForSingleObject(process, 5000);
        if (stopped == win.WAIT_FAILED) return winError();
        if (stopped != win.WAIT_OBJECT_0) return error.ProcessStopTimeout;
        const start_ms = win.GetTickCount64();
        while (win.GetTickCount64() - start_ms < 20000) {
            const identity = findDwm(application.session) catch |failure| {
                if (failure != error.DwmNotFound) return failure;
                win.Sleep(100);
                continue;
            };
            if (identity.pid != old_pid) {
                const replacement = try openTarget(application.session);
                application.target.close();
                application.target = replacement;
                try application.refresh();
                var message_buffer: [256]u8 = undefined;
                try application.setStatus(try std.fmt.bufPrint(
                    &message_buffer,
                    "重启成功：PID {d} → {d}。请观察新的 CPU 和光照计数。",
                    .{ old_pid, application.target.identity.pid },
                ));
                return;
            }
            win.Sleep(100);
        }
        return error.ReplacementTimeout;
    }
};

fn run(inspect: bool) !void {
    var privilege = try DebugPrivilege.enable();
    defer privilege.restore();
    const session = try sessionId(win.GetCurrentProcessId());
    if (session == 0) return error.InteractiveSessionRequired;
    var application = Application{ .target = try openTarget(session), .session = session };
    defer application.target.close();
    if (inspect) {
        win.Sleep(1000);
        try application.target.sample();
        return printInspection(&application.target);
    }
    try application.refresh();
    try application.setStatus("身份校验通过：系统路径、微软签名、winlogon 父进程。尚未执行重启。");
    const buttons = [_]DialogButton{
        .{ .nButtonID = restart_button, .pszButtonText = wide("重启 DWM…") },
        .{ .nButtonID = refresh_button, .pszButtonText = wide("立即刷新") },
        .{ .nButtonID = win.IDCANCEL, .pszButtonText = wide("关闭") },
    };
    var configuration = std.mem.zeroes(DialogConfiguration);
    configuration.cbSize = @sizeOf(DialogConfiguration);
    configuration.dwFlags = win.TDF_ALLOW_DIALOG_CANCELLATION | win.TDF_CALLBACK_TIMER;
    configuration.pszWindowTitle = wide("DWM 状态与重启");
    configuration.pszMainInstruction = wide("桌面窗口管理器 · 实时状态");
    configuration.pszContent = &application.content;
    configuration.pszFooter = &application.status;
    configuration.cButtons = buttons.len;
    configuration.pButtons = &buttons;
    configuration.nDefaultButton = win.IDCANCEL;
    configuration.pfCallback = dialogCallback;
    configuration.lpCallbackData = @intCast(@intFromPtr(&application));
    configuration.cxWidth = 390;
    const result = TaskDialogIndirect(&configuration, null, null, null);
    if (result < 0) {
        native_error = @bitCast(result);
        return error.DialogFailed;
    }
}

fn dialogCallback(dialog: win.HWND, notification: win.UINT, parameter: win.WPARAM, _: win.LPARAM, context: win.LONG_PTR) callconv(.winapi) win.HRESULT {
    const application: *Application = @ptrFromInt(@as(usize, @intCast(context)));
    application.dialog = dialog;
    if (application.modal) return 0;
    if (notification == win.TDN_TIMER) {
        if (!application.paused and win.GetTickCount64() - application.updated_ms >= 2000) {
            application.refresh() catch |failure| reportDialogFailure(application, failure);
        }
    } else if (notification == win.TDN_BUTTON_CLICKED) {
        if (parameter == restart_button) {
            application.modal = true;
            defer application.modal = false;
            const confirmation = win.MessageBoxW(dialog, wide("确认重启当前会话的 DWM？\n\n屏幕会短暂闪黑，远程画面可能中断。\n此操作不执行注销，也不会主动关闭你的应用。"), wide("确认重启 DWM"), win.MB_YESNO | win.MB_ICONWARNING | win.MB_DEFBUTTON2);
            if (confirmation == 0) {
                reportDialogFailure(application, winError());
            } else if (confirmation == win.IDYES) {
                application.restart() catch |failure| reportDialogFailure(application, failure);
            }
            return 1;
        }
        if (parameter == refresh_button) {
            application.refresh() catch |failure| reportDialogFailure(application, failure);
            return 1;
        }
    }
    return 0;
}

fn findDwm(session: u32) !ProcessIdentity {
    const snapshot = win.CreateToolhelp32Snapshot(win.TH32CS_SNAPPROCESS, 0);
    if (snapshot == win.INVALID_HANDLE_VALUE) return winError();
    defer std.debug.assert(win.CloseHandle(snapshot) != 0);
    var entry = std.mem.zeroes(win.PROCESSENTRY32W);
    entry.dwSize = @sizeOf(win.PROCESSENTRY32W);
    try checked(win.Process32FirstW(snapshot, &entry));
    var result: ?ProcessIdentity = null;
    while (true) {
        if (win.lstrcmpiW(&entry.szExeFile, wide("dwm.exe")) == 0) {
            if (try sessionId(entry.th32ProcessID) == session) {
                if (result != null) return error.MultipleDwmProcesses;
                result = .{ .pid = entry.th32ProcessID, .parent = entry.th32ParentProcessID };
            }
        }
        if (win.Process32NextW(snapshot, &entry) == 0) {
            if (win.GetLastError() != win.ERROR_NO_MORE_FILES) return winError();
            break;
        }
    }
    return result orelse error.DwmNotFound;
}

fn openTarget(session: u32) !Target {
    const identity = try findDwm(session);
    const process = win.OpenProcess(win.PROCESS_QUERY_INFORMATION | win.PROCESS_VM_READ | win.SYNCHRONIZE, 0, identity.pid);
    if (process == null) return winError();
    errdefer std.debug.assert(win.CloseHandle(process) != 0);
    try validateIdentity(process, identity, session);
    const times = try processTimes(process);
    return .{
        .handle = process,
        .identity = identity,
        .creation = times.creation,
        .cpu_ticks = times.cpu,
        .sampled_ms = win.GetTickCount64(),
    };
}

fn validateIdentity(process: win.HANDLE, identity: ProcessIdentity, session: u32) !void {
    if (try sessionId(identity.pid) != session) return error.WrongSession;
    var expected_path: [1024:0]u16 = @splat(0);
    try executablePath(wide("\\dwm.exe"), &expected_path);
    try checkPath(process, &expected_path);
    try verifyMicrosoft(&expected_path);
    const parent = win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, 0, identity.parent);
    if (parent == null) return winError();
    defer std.debug.assert(win.CloseHandle(parent) != 0);
    if (try sessionId(identity.parent) != session) return error.WrongParent;
    try executablePath(wide("\\winlogon.exe"), &expected_path);
    try checkPath(parent, &expected_path);
    var critical: win.BOOL = 0;
    try checked(win.IsProcessCritical(process, &critical));
    if (critical != 0) return error.CriticalProcess;
}

fn executablePath(name: [:0]const u16, output: *[1024:0]u16) !void {
    const length = win.GetSystemDirectoryW(output, output.len);
    if (length == 0) return winError();
    if (length + name.len >= output.len) return error.PathTooLong;
    @memcpy(output[length..][0..name.len], name);
    output[length + name.len] = 0;
}

fn checkPath(process: win.HANDLE, expected: [*:0]const u16) !void {
    var actual: [1024:0]u16 = @splat(0);
    var length: win.DWORD = actual.len;
    try checked(win.QueryFullProcessImageNameW(process, 0, &actual, &length));
    if (win.lstrcmpiW(&actual, expected) != 0) return error.UnexpectedExecutable;
}

fn verifyMicrosoft(path: [*:0]const u16) !void {
    const file = win.CreateFileW(path, win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_DELETE, null, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, null);
    if (file == win.INVALID_HANDLE_VALUE) return winError();
    defer std.debug.assert(win.CloseHandle(file) != 0);
    var administration: win.HCATADMIN = null;
    try checked(win.CryptCATAdminAcquireContext2(&administration, null, wide("SHA256"), null, 0));
    defer std.debug.assert(win.CryptCATAdminReleaseContext(administration, 0) != 0);
    var hash: [32]u8 = undefined;
    var hash_size: win.DWORD = hash.len;
    try checked(win.CryptCATAdminCalcHashFromFileHandle2(administration, file, &hash_size, &hash, 0));
    if (hash_size != hash.len) return error.UnexpectedSignatureHashSize;
    const catalog = win.CryptCATAdminEnumCatalogFromHash(administration, &hash, hash_size, 0, null);
    if (catalog == null) return error.SignatureCatalogNotFound;
    defer std.debug.assert(win.CryptCATAdminReleaseCatalogContext(administration, catalog, 0) != 0);
    var catalog_info = std.mem.zeroes(win.CATALOG_INFO);
    catalog_info.cbStruct = @sizeOf(win.CATALOG_INFO);
    try checked(win.CryptCATCatalogInfoFromContext(catalog, &catalog_info, 0));
    var member_tag: [64:0]u16 = @splat(0);
    const digits = "0123456789ABCDEF";
    for (hash, 0..) |value, index| {
        member_tag[index * 2] = digits[value >> 4];
        member_tag[index * 2 + 1] = digits[value & 15];
    }
    var catalog_trust = std.mem.zeroes(win.WINTRUST_CATALOG_INFO);
    catalog_trust.cbStruct = @sizeOf(win.WINTRUST_CATALOG_INFO);
    catalog_trust.pcwszCatalogFilePath = &catalog_info.wszCatalogFile;
    catalog_trust.pcwszMemberTag = &member_tag;
    catalog_trust.pcwszMemberFilePath = path;
    catalog_trust.hMemberFile = file;
    catalog_trust.pbCalculatedFileHash = &hash;
    catalog_trust.cbCalculatedFileHash = hash_size;
    catalog_trust.hCatAdmin = administration;
    var data = std.mem.zeroes(win.WINTRUST_DATA);
    data.cbStruct = @sizeOf(win.WINTRUST_DATA);
    data.dwUIChoice = win.WTD_UI_NONE;
    data.dwUnionChoice = win.WTD_CHOICE_CATALOG;
    data.unnamed_0.pCatalog = &catalog_trust;
    data.dwStateAction = win.WTD_STATEACTION_VERIFY;
    data.dwProvFlags = win.WTD_CACHE_ONLY_URL_RETRIEVAL;
    var action = win.GUID{ .Data1 = 0x00aac56b, .Data2 = 0xcd44, .Data3 = 0x11d0, .Data4 = .{ 0x8c, 0xc2, 0, 0xc0, 0x4f, 0xc2, 0x95, 0xee } };
    const result = win.WinVerifyTrust(null, &action, &data);
    defer {
        data.dwStateAction = win.WTD_STATEACTION_CLOSE;
        std.debug.assert(win.WinVerifyTrust(null, &action, &data) == 0);
    }
    if (result != 0) {
        native_error = @bitCast(result);
        return error.SignatureVerificationFailed;
    }
    const provider = WTHelperProvDataFromStateData(data.hWVTStateData) orelse return error.SignatureProviderMissing;
    const signer = WTHelperGetProvSignerFromChain(provider, 0, 0, 0) orelse return error.SignerMissing;
    const certificate = WTHelperGetProvCertFromChain(signer, 0) orelse return error.SignerMissing;
    var name: [256:0]u16 = @splat(0);
    if (win.CertGetNameStringW(certificate.pCert, win.CERT_NAME_SIMPLE_DISPLAY_TYPE, 0, null, &name, name.len) == 0) return winError();
    if (win.lstrcmpiW(&name, wide("Microsoft Windows")) != 0) return error.UnexpectedSigner;
}

const ProcessTimes = struct { creation: u64, cpu: u64 };

fn processTimes(process: win.HANDLE) !ProcessTimes {
    var creation: win.FILETIME = undefined;
    var exit_time: win.FILETIME = undefined;
    var kernel: win.FILETIME = undefined;
    var user: win.FILETIME = undefined;
    try checked(win.GetProcessTimes(process, &creation, &exit_time, &kernel, &user));
    return .{ .creation = fileTime(creation), .cpu = fileTime(kernel) + fileTime(user) };
}

fn fileTime(value: win.FILETIME) u64 {
    return (@as(u64, value.dwHighDateTime) << 32) | value.dwLowDateTime;
}

fn moduleBase(process: win.HANDLE) !usize {
    var needed: win.DWORD = 0;
    try checked(win.EnumProcessModulesEx(process, null, 0, &needed, win.LIST_MODULES_ALL));
    const modules = try allocator.alloc(win.HMODULE, needed / @sizeOf(win.HMODULE));
    defer allocator.free(modules);
    const capacity: win.DWORD = @intCast(modules.len * @sizeOf(win.HMODULE));
    try checked(win.EnumProcessModulesEx(process, modules.ptr, capacity, &needed, win.LIST_MODULES_ALL));
    if (needed > capacity) return error.ModulesChanged;
    for (modules[0 .. needed / @sizeOf(win.HMODULE)]) |module| {
        var name: [260:0]u16 = @splat(0);
        const length = win.GetModuleBaseNameW(process, module, &name, name.len);
        if (length == 0) return winError();
        if (length == name.len) return error.ModuleNameTruncated;
        if (win.lstrcmpiW(&name, wide("dwmcore.dll")) == 0) return @intFromPtr(module);
    }
    return error.DwmModuleNotLoaded;
}

fn readValue(comptime Value: type, process: win.HANDLE, address: usize) !Value {
    var output: Value = undefined;
    var received: win.SIZE_T = 0;
    try checked(win.ReadProcessMemory(process, @ptrFromInt(address), &output, @sizeOf(Value), &received));
    if (received != @sizeOf(Value)) return error.ShortProcessRead;
    return output;
}

fn checkLayout(process: win.HANDLE, base: usize) !void {
    if (try readValue(u16, process, base) != 0x5a4d) return error.UnsupportedDwmLayout;
    const header = base + try readValue(u32, process, base + 0x3c);
    if (try readValue(u32, process, header) != 0x4550) return error.UnsupportedDwmLayout;
    if (try readValue(u16, process, header + 24) != 0x20b) return error.UnsupportedDwmLayout;
    const directory_rva = try readValue(u32, process, header + 0xb8);
    const directory_size = try readValue(u32, process, header + 0xbc);
    if (directory_size % 28 != 0) return error.UnsupportedDwmLayout;
    var offset: usize = 0;
    while (offset < directory_size) : (offset += 28) {
        const entry = base + directory_rva + offset;
        if (try readValue(u32, process, entry + 12) == 2) {
            const codeview_rva = try readValue(u32, process, entry + 20);
            const codeview = try readValue([24]u8, process, base + codeview_rva);
            const expected = [_]u8{ 0x52, 0x53, 0x44, 0x53, 0xc9, 0xc9, 0xf0, 0xdc, 0xef, 0xba, 0xcc, 0xe1, 0x9a, 0xc4, 0x14, 0x0d, 0x68, 0x3d, 0xe8, 0xca, 1, 0, 0, 0 };
            if (std.mem.eql(u8, &codeview, &expected)) return;
            return error.UnsupportedDwmLayout;
        }
    }
    return error.UnsupportedDwmLayout;
}

fn readCounts(process: win.HANDLE) !Counts {
    const base = try moduleBase(process);
    try checkLayout(process, base);
    const composition = try readValue(usize, process, base + 0x44e190);
    const sentinel = try readValue(usize, process, composition + 0x1868);
    const expected_count = try readValue(u64, process, composition + 0x1870);
    const first = try readValue(usize, process, sentinel);
    var nodes = std.AutoHashMap(usize, void).init(allocator);
    defer nodes.deinit();
    var lights = std.AutoHashMap(usize, void).init(allocator);
    defer lights.deinit();
    var current = first;
    var previous = sentinel;
    var processed: u64 = 0;
    while (processed < expected_count) : (processed += 1) {
        if (current == sentinel or nodes.contains(current)) return error.CensusChanged;
        try nodes.put(current, {});
        const node = try readValue(ListNode, process, current);
        if (node.backward != previous) return error.CensusChanged;
        if (try readValue(usize, process, node.visual) != base + 0x327b88) return error.UnsupportedDwmLayout;
        if (node.lights_end < node.lights_begin or node.lights_capacity < node.lights_end) return error.InvalidLightVector;
        if ((node.lights_end - node.lights_begin) % @sizeOf(usize) != 0) return error.InvalidLightVector;
        var light_address = node.lights_begin;
        while (light_address < node.lights_end) : (light_address += @sizeOf(usize)) {
            const light = try readValue(usize, process, light_address);
            if (light == 0) return error.InvalidLightVector;
            try lights.put(light, {});
        }
        previous = current;
        current = node.forward;
    }
    if (current != sentinel) return error.CensusChanged;
    if (try readValue(usize, process, sentinel + 8) != previous) return error.CensusChanged;
    if (try readValue(usize, process, sentinel) != first) return error.CensusChanged;
    if (try readValue(u64, process, composition + 0x1870) != expected_count) return error.CensusChanged;
    return .{ .entries = processed, .lights = lights.count() };
}

const DebugPrivilege = struct {
    token: win.HANDLE,
    previous: win.TOKEN_PRIVILEGES,

    fn enable() !DebugPrivilege {
        var token: win.HANDLE = null;
        try checked(win.OpenProcessToken(win.GetCurrentProcess(), win.TOKEN_ADJUST_PRIVILEGES | win.TOKEN_QUERY, &token));
        errdefer std.debug.assert(win.CloseHandle(token) != 0);
        var requested = std.mem.zeroes(win.TOKEN_PRIVILEGES);
        requested.PrivilegeCount = 1;
        try checked(win.LookupPrivilegeValueW(null, wide("SeDebugPrivilege"), &requested.Privileges[0].Luid));
        requested.Privileges[0].Attributes = win.SE_PRIVILEGE_ENABLED;
        var previous = std.mem.zeroes(win.TOKEN_PRIVILEGES);
        var size: win.DWORD = @sizeOf(win.TOKEN_PRIVILEGES);
        win.SetLastError(0);
        try checked(win.AdjustTokenPrivileges(token, 0, &requested, size, &previous, &size));
        if (win.GetLastError() == win.ERROR_NOT_ALL_ASSIGNED) return error.AdministratorRequired;
        return .{ .token = token, .previous = previous };
    }

    fn restore(privilege: *DebugPrivilege) void {
        std.debug.assert(win.AdjustTokenPrivileges(privilege.token, 0, &privilege.previous, 0, null, null) != 0);
        std.debug.assert(win.CloseHandle(privilege.token) != 0);
    }
};

fn sessionId(pid: u32) !u32 {
    var session: win.DWORD = 0;
    try checked(win.ProcessIdToSessionId(pid, &session));
    return session;
}

fn checked(result: win.BOOL) !void {
    if (result == 0) return winError();
}

fn winError() error{WindowsApiFailed} {
    native_error = win.GetLastError();
    return error.WindowsApiFailed;
}

fn setWide(output: []u16, input: []const u8) !void {
    const length = try std.unicode.utf8ToUtf16Le(output, input);
    if (length >= output.len) return error.TextTooLong;
    output[length] = 0;
}

fn showError(owner: win.HWND, failure: anyerror) void {
    var message_buffer: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&message_buffer, "操作失败：{s}\nWindows 错误码：{d}\n\n未执行其他恢复操作。", .{ @errorName(failure), native_error }) catch unreachable;
    var message: [512:0]u16 = @splat(0);
    setWide(&message, text) catch unreachable;
    _ = win.MessageBoxW(owner, &message, wide("DWM 工具 · 错误"), win.MB_OK | win.MB_ICONERROR);
}

fn reportDialogFailure(application: *Application, failure: anyerror) void {
    const previous_modal = application.modal;
    application.modal = true;
    defer application.modal = previous_modal;
    application.paused = true;
    showError(application.dialog, failure);
    application.setStatus("操作失败，自动刷新已暂停。可点击“立即刷新”重试。") catch unreachable;
    application.updated_ms = win.GetTickCount64();
}

fn inspectRequested() !bool {
    var count: c_int = 0;
    const arguments = win.CommandLineToArgvW(win.GetCommandLineW(), &count);
    if (arguments == null) return winError();
    defer std.debug.assert(win.LocalFree(@ptrCast(arguments)) == null);
    if (count == 1) return false;
    if (count == 2 and win.lstrcmpiW(arguments[1], wide("--inspect")) == 0) return true;
    return error.UnknownArgument;
}

fn printInspection(target: *const Target) !void {
    var output_buffer: [1024]u8 = undefined;
    var count_buffer: [512]u8 = undefined;
    const counts = switch (target.counts) {
        .available => |value| try std.fmt.bufPrint(&count_buffer, "\"entries\":{d},\"lights\":{d},\"countStatus\":\"available\"", .{ value.entries, value.lights }),
        .unsupported => "\"entries\":null,\"lights\":null,\"countStatus\":\"unsupported\"",
        .failed => |problem| try std.fmt.bufPrint(&count_buffer, "\"entries\":null,\"lights\":null,\"countStatus\":\"{s}\",\"nativeError\":{d}", .{ @errorName(problem.failure), problem.code }),
    };
    const output = try std.fmt.bufPrint(&output_buffer, "{{\"pid\":{d},\"cpuPercent\":{d:.3},\"privateBytes\":{d},{s}}}\n", .{ target.identity.pid, target.cpu_percent orelse return error.CpuNotSampled, target.private_bytes, counts });
    const handle = win.GetStdHandle(@bitCast(@as(i32, -11)));
    var written: win.DWORD = 0;
    try checked(win.WriteFile(handle, output.ptr, @intCast(output.len), &written, null));
    if (written != output.len) return error.ShortOutputWrite;
}

fn printInspectionError(failure: anyerror) !void {
    var buffer: [512]u8 = undefined;
    const output = try std.fmt.bufPrint(&buffer, "{{\"status\":\"error\",\"error\":\"{s}\",\"nativeError\":{d}}}\n", .{ @errorName(failure), native_error });
    const handle = win.GetStdHandle(@bitCast(@as(i32, -12)));
    var written: win.DWORD = 0;
    try checked(win.WriteFile(handle, output.ptr, @intCast(output.len), &written, null));
    if (written != output.len) return error.ShortOutputWrite;
}

comptime {
    std.debug.assert(@offsetOf(ListNode, "flags") == 0x30);
    std.debug.assert(@sizeOf(ListNode) == 0x38);
    std.debug.assert(@sizeOf(usize) == 8);
    std.debug.assert(@offsetOf(win.WINTRUST_CATALOG_INFO, "hCatAdmin") == 64);
    std.debug.assert(@sizeOf(win.WINTRUST_CATALOG_INFO) == 72);
    std.debug.assert(@sizeOf(DialogConfiguration) == 160);
    std.debug.assert(@sizeOf(DialogButton) == 12);
}
