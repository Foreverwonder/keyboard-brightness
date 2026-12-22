#Requires AutoHotkey v2.0
#SingleInstance Off
; ============================================================================
;  键盘亮度调节  v4.0（事件驱动 + 内核直通 + 零后台轮询）
;
;  作用：把键盘上任意两个键变成「屏幕变暗 / 变亮」，
;        并按 Windows 原生样式弹出亮度条；锁屏（含登录界面）时也能用。
;
;  v4.0 相对 v3.5 的第一性原理架构升级：
;    1. 彻底消灭空载 CPU 消耗：
;       - --lock 锁屏分身改用 WTSRegisterSessionNotification 系统事件驱动
;         （替换原 300ms 死循环轮询），仅在锁定瞬间用短时有界定时器抢键；
;       - --boot 启动器改用 WaitForSingleObject 内核句柄阻塞等待子进程退出
;         （替换原 2000ms ProcessExist 轮询），平时 0% CPU 深度休眠。
;    2. 1ms 原生 RawInput 设备检测：
;       - 替换缓慢的 WMI Win32_PnPEntity 查询（零 COM/WMI 开销）。
;    3. 3ms 内核 \\.\LCD IOCTL 直通亮度调节 + WMI 自动回退：
;       - 优先直接读写 \\.\LCD 驱动接口（保留独立的 AC/DC 亮度通道）；
;       - 普通权限若无 \\.\LCD 写句柄则自动无缝回退 WMI（超时参数改为 0）。
;    4. 400ms 目标亮度合并缓存：
;       - 消除连按时硬件渐变未完成读到旧值导致的重复跳步（如 42→47 两次）。
;    5. 修复 ShowBrightnessOSD() 的 COM 接口引用泄漏（p / sp 正确 ObjRelease），
;       并移除 AfterUnlock() 中已废弃的 InstallKeybdHook(true, true)。
;
;  本文件保持与 v3.5 配置.ini、--selftest、--boot、--lock 100% 兼容。
; ============================================================================

APP_NAME := "键盘亮度调节"
APP_VER  := "4.0"
BASE_DIR := A_ScriptDir
CFG_FILE := BASE_DIR "\配置.ini"
LOG_FILE := BASE_DIR "\bright.log"
LOG_MAX  := 102400          ; 日志超过 100KB 就清空重来

; 兜底必须抢在所有初始化之前装好：配置读崩了也要只写日志，不弹框。
OnError(QuietError)

global ALIAS := Map(
    "MediaStop",       0xB2,
    "MediaPrev",       0xB1,
    "MediaNext",       0xB0,
    "MediaPlayPause",  0xB3,
    "VolumeUp",        0xAF,
    "VolumeDown",      0xAE,
    "VolumeMute",      0xAD,
    "BrowserBack",     0xA6,
    "BrowserForward",  0xA7,
    "BrowserRefresh",  0xA8,
    "BrowserHome",     0xAC
)

global CFG             := LoadConfig()
global HOTKEYS         := []           ; 已注册的热键表达式
global MAPPING_ON      := ""
global CAPTURED_VK     := 0
global LAST_TICK       := 0
global REACQ_LEFT      := 0            ; 主程序解锁后回抢热键的剩余尝试次数
global LOCK_ACQ_LEFT   := 0            ; 锁屏分身锁屏后抢热键的剩余尝试次数
global LOCK_HOTKEYS_ON := false
global LOCK_LAST_STATE := ""
global SELFTEST        := (A_Args.Length > 0 && A_Args[1] = "--selftest")

; ---------- 角色分流：同一份脚本的三种身份 ----------
if (A_Args.Length >= 1 && A_Args[1] = "--boot") {
    try RunBoot()
    catch as e {
        Log("启动器异常：" e.Message "（第 " e.Line " 行）")
    }
    ExitApp
}
if (A_Args.Length >= 1 && A_Args[1] = "--lock") {
    Persistent(true)
    try RunLock()
    catch as e {
        Log("锁屏分身异常：" e.Message "（第 " e.Line " 行）")
        ExitApp
    }
    return
}

; 正常主程序只允许一份（命名互斥量，不干扰 --boot / --lock）。
if (!SELFTEST && !TakeMainMutex())
    ExitApp

A_IconTip := APP_NAME "  v" APP_VER

; ------------------------------- 启动 ------------------------------------
try ProcessSetPriority("AboveNormal")

LearnMissingKeys()
RegisterMapping()
if (!SELFTEST)
    SyncStartup(CFG.Autostart)
RefreshDeviceState()
if (MAPPING_ON && !SELFTEST)
    StartReacquireHotkeys()
InitSessionWatch()
OnMessage(0x0219, OnDeviceChange)   ; WM_DEVICECHANGE：插拔键盘时重新判断
Log("启动  v" APP_VER "   变暗=" CFG.Dim "   变亮=" CFG.Bright "   步长=" CFG.Step)

if (SELFTEST) {
    Log("自检通过   热键 " HOTKEYS.Length " 个   键盘在位=" (IsKeyboardPresent() ? "是" : "否"))
    ExitApp
}
return

; ------------------------------- 配置 ------------------------------------
ReadCfgText() {
    global CFG_FILE
    try {
        txt := FileRead(CFG_FILE, "UTF-8")
        if (!InStr(txt, "[按键]")) {
            alt := FileRead(CFG_FILE, "CP936")
            if (InStr(alt, "[按键]"))
                return alt
        }
        return txt
    }
    return ""
}

GetIni(section, key, def, text) {
    cur := ""
    for line in StrSplit(text, "`n", "`r") {
        t := Trim(line)
        if (t = "" || SubStr(t, 1, 1) = ";" || SubStr(t, 1, 1) = "#")
            continue
        if (SubStr(t, 1, 1) = "[" && SubStr(t, -1) = "]") {
            cur := Trim(t, "[]")
            continue
        }
        if (cur != section)
            continue
        eq := InStr(t, "=")
        if (!eq)
            continue
        if (Trim(SubStr(t, 1, eq - 1)) = key)
            return Trim(SubStr(t, eq + 1))
    }
    return def
}

SetIniValue(key, value, text) {
    return RegExReplace(text, "m)^[ \t]*" key "[ \t]*=.*$", key "=" value)
}

SaveCfgText(text) {
    global CFG_FILE
    try {
        f := FileOpen(CFG_FILE, "w", "UTF-8-RAW")
        f.Write(text)
        f.Close()
    }
}

LoadConfig() {
    txt := ReadCfgText()
    c := {}
    c.Dim       := GetIni("按键", "变暗", "MediaStop", txt)
    c.Bright    := GetIni("按键", "变亮", "MediaPrev", txt)
    sStep       := GetIni("亮度", "步长", "5", txt)
    c.Step      := IsInteger(sStep) ? Integer(sStep) : 5
    if (c.Step < 1 || c.Step > 50)
        c.Step := 5
    c.DevID     := GetIni("设备", "键盘ID", "", txt)
    c.Autostart := GetIni("其他", "开机自启", "否", txt) = "是"
    c.DoLog     := GetIni("其他", "记日志", "是", txt) = "是"
    return c
}

KeyExpr(name) {
    global ALIAS
    if (name = "")
        return ""
    if (ALIAS.Has(name))
        return "vk" Format("{:02X}", ALIAS[name])
    return name
}

VkToName(vk) {
    global ALIAS
    for k, v in ALIAS
        if (v = vk)
            return k
    if (vk >= 0x70 && vk <= 0x87)
        return "F" (vk - 0x6F)
    if ((vk >= 0x30 && vk <= 0x39) || (vk >= 0x41 && vk <= 0x5A))
        return Chr(vk)
    return Format("vk{:02X}", vk)
}

; ----------------------------- 按键学习 ----------------------------------
LearnMissingKeys() {
    global CFG
    if (CFG.Dim = "?") {
        vk := WaitForKey("现在设置「变暗」键")
        if (vk) {
            CFG.Dim := VkToName(vk)
            SaveCfgText(SetIniValue("变暗", CFG.Dim, ReadCfgText()))
            Log("学习：变暗 = " CFG.Dim)
        }
    }
    if (CFG.Bright = "?") {
        vk := WaitForKey("现在设置「变亮」键")
        if (vk) {
            CFG.Bright := VkToName(vk)
            SaveCfgText(SetIniValue("变亮", CFG.Bright, ReadCfgText()))
            Log("学习：变亮 = " CFG.Bright)
        }
    }
}

WaitForKey(title) {
    global CAPTURED_VK
    CAPTURED_VK := 0
    Log("等待按键：" title)
    SoundBeep(900, 120)
    Sleep(200)
    SoundBeep(900, 120)
    ToolTip(title "：请按一下键盘上想用的那个键（10 秒内）", 200, 120)
    hook := InputHook("L0 I0 T10")
    hook.KeyOpt("{All}", "N")
    hook.OnKeyDown := OnCaptureKey
    hook.Start()
    hook.Wait()
    try hook.Stop()
    ToolTip()
    return CAPTURED_VK
}

OnCaptureKey(hook, vk, sc) {
    global CAPTURED_VK
    if (vk = 0x10 || vk = 0x11 || vk = 0x12 || vk = 0x5B || vk = 0x5C
        || vk = 0xA0 || vk = 0xA1 || vk = 0xA2 || vk = 0xA3 || vk = 0xA4 || vk = 0xA5)
        return
    CAPTURED_VK := vk
    hook.Stop()
}

; ----------------------------- 热键注册 ----------------------------------
RegisterMapping() {
    global CFG, HOTKEYS
    HOTKEYS := []
    pairs := [["dim", CFG.Dim], ["bright", CFG.Bright]]
    seen := Map()
    for p in pairs {
        expr := KeyExpr(p[2])
        if (expr = "") {
            Log("键名看不懂，跳过：" p[2])
            continue
        }
        if (seen.Has(StrUpper(expr))) {
            Log("两个动作填了同一个键（" p[2] "），只保留第一个")
            continue
        }
        seen[StrUpper(expr)] := true
        delta := (p[1] = "dim") ? -CFG.Step : CFG.Step
        try {
            Hotkey(expr, BrightnessStep.Bind(delta), "Off")
            HOTKEYS.Push(expr)
        } catch as e {
            Log("注册失败 " expr "：" e.Message)
        }
    }
}

RefreshDeviceState() {
    global MAPPING_ON, HOTKEYS
    present := IsKeyboardPresent()
    if (present = MAPPING_ON)
        return
    MAPPING_ON := present
    for expr in HOTKEYS {
        try Hotkey(expr, present ? "On" : "Off")
    }
    Log(present ? "键盘在位 → 映射启用" : "键盘不在 → 映射停用")
}

; v4.0: 1ms 原生 RawInput 枚举键盘设备（零 WMI/COM 开销）
IsKeyboardPresent() {
    global CFG
    if (CFG.DevID = "")
        return true
    elemSize := A_PtrSize * 2           ; 64位=16B, 32位=8B (RAWINPUTDEVICELIST)
    num := 0
    if (DllCall("user32\GetRawInputDeviceList", "Ptr", 0, "UInt*", &num, "UInt", elemSize, "UInt") = 0xFFFFFFFF || num = 0)
        return true                     ; API 异常时宁可放行，不误停热键
    buf := Buffer(num * elemSize, 0)
    count := DllCall("user32\GetRawInputDeviceList", "Ptr", buf, "UInt*", &num, "UInt", elemSize, "UInt")
    if (count = 0xFFFFFFFF || count = 0)
        return true
    kbCount := 0
    nameBuf := Buffer(1024, 0)
    loop count {
        off := (A_Index - 1) * elemSize
        dwType := NumGet(buf, off + A_PtrSize, "UInt")
        if (dwType != 1)                ; RIM_TYPEKEYBOARD = 1
            continue
        kbCount += 1
        hDev := NumGet(buf, off, "Ptr")
        chars := 512
        ret := DllCall("user32\GetRawInputDeviceInfoW", "Ptr", hDev, "UInt", 0x20000007, "Ptr", nameBuf, "UInt*", &chars, "UInt")
        if (ret > 0 && ret != 0xFFFFFFFF) {
            devName := StrGet(nameBuf, "UTF-16")
            if (InStr(devName, CFG.DevID))
                return true
        }
    }
    return (kbCount = 0) ? true : false
}

OnDeviceChange(wParam, lParam, msg, hwnd) {
    if (wParam = 0x8000 || wParam = 0x8004)
        SetTimer(RefreshDeviceState, -800)
    return 0
}

; --------------------------- 会话事件（锁屏/解锁） -------------------------
InitSessionWatch() {
    try {
        ok := DllCall("Wtsapi32\WTSRegisterSessionNotification", "Ptr", A_ScriptHwnd, "UInt", 0, "Int")
        if (ok)
            OnMessage(0x02B1, OnSessionChange)   ; WM_WTSSESSION_CHANGE
        else
            Log("会话通知注册失败")
    } catch as e {
        Log("会话通知异常：" e.Message)
    }
}

OnSessionChange(wParam, lParam, msg, hwnd) {
    if (wParam = 7) {                   ; WTS_SESSION_LOCK
        Log("会话已锁定 → 让出热键给锁屏助手")
        SetTimer(AfterUnlock, 0)
        ReleaseHotkeys()
    } else if (wParam = 8) {            ; WTS_SESSION_UNLOCK
        Log("会话已解锁 → 立刻收回热键")
        SetTimer(AfterUnlock, -5000)
        StartReacquireHotkeys()
    } else if (wParam = 5) {            ; WTS_SESSION_LOGON
        Log("会话已登录 → 立刻收回热键")
        SetTimer(AfterUnlock, -5000)
        StartReacquireHotkeys()
    }
    return 0
}

ReleaseHotkeys() {
    global HOTKEYS
    SetTimer(TryReacquireHotkeys, 0)
    for expr in HOTKEYS {
        try Hotkey(expr, "Off")
    }
    Log("热键已释放")
}

StartReacquireHotkeys() {
    global REACQ_LEFT
    REACQ_LEFT := 30
    SetTimer(TryReacquireHotkeys, 300)
    TryReacquireHotkeys()
}

TryReacquireHotkeys() {
    global HOTKEYS, MAPPING_ON, REACQ_LEFT
    if (!MAPPING_ON) {
        SetTimer(TryReacquireHotkeys, 0)
        return
    }
    ok := true
    for expr in HOTKEYS {
        try Hotkey(expr, "On")
        catch {
            ok := false
            break
        }
    }
    if (ok) {
        SetTimer(TryReacquireHotkeys, 0)
        Log("热键已就绪")
        return
    }
    REACQ_LEFT -= 1
    if (REACQ_LEFT <= 0) {
        SetTimer(TryReacquireHotkeys, 0)
        Log("收回热键超时：锁屏助手可能还占着")
    }
}

; v4.0: 移除已废弃的 InstallKeybdHook(true, true)，仅复核热键与按需预热
AfterUnlock() {
    global HOTKEYS, MAPPING_ON
    if (A_IsSuspended) {
        Log("处于暂停状态，跳过复核")
        return
    }
    for expr in HOTKEYS {
        try Hotkey(expr, MAPPING_ON ? "On" : "Off")
    }
    policy := 0, ac := 0, dc := 0
    if (LcdQueryRaw(&policy, &ac, &dc)) {
        cur := (policy = 1) ? ac : dc
        Log("解锁复核完成（LCD 直通）  当前亮度 " cur)
        return
    }
    try {
        cur := GetWmi().ExecQuery("SELECT CurrentBrightness FROM WmiMonitorBrightness").ItemIndex(0).CurrentBrightness
        Log("解锁预热完成（WMI 回退）  当前亮度 " cur)
    } catch as e {
        GetWmi(true)
        Log("解锁预热失败：" e.Message)
    }
}

; ------------------------------- 亮度 ------------------------------------
; v4.0: 直接读写内核 \\.\LCD 驱动（~3ms），保留独立的 AC/DC 亮度通道
LcdQueryRaw(&policy, &ac, &dc) {
    h := DllCall("kernel32\CreateFileW", "WStr", "\\.\LCD", "UInt", 0xC0000000, "UInt", 3,
                 "Ptr", 0, "UInt", 3, "UInt", 0, "Ptr", 0, "Ptr")
    if (h = -1 || h = 0)
        return false
    buf := Buffer(3, 0)
    ret := 0
    ok := DllCall("kernel32\DeviceIoControl", "Ptr", h, "UInt", 0x00230498,
                  "Ptr", 0, "UInt", 0, "Ptr", buf, "UInt", 3, "UInt*", &ret, "Ptr", 0, "Int")
    DllCall("kernel32\CloseHandle", "Ptr", h)
    if (!ok || ret < 3)
        return false
    policy := NumGet(buf, 0, "UChar")
    ac     := NumGet(buf, 1, "UChar")
    dc     := NumGet(buf, 2, "UChar")
    return true
}

LcdSetRaw(nv, policy, prevAC, prevDC) {
    h := DllCall("kernel32\CreateFileW", "WStr", "\\.\LCD", "UInt", 0xC0000000, "UInt", 3,
                 "Ptr", 0, "UInt", 3, "UInt", 0, "Ptr", 0, "Ptr")
    if (h = -1 || h = 0)
        return false
    setPol := (policy = 0) ? 3 : policy
    newAC  := (setPol & 1) ? nv : prevAC
    newDC  := (setPol & 2) ? nv : prevDC
    buf := Buffer(3, 0)
    NumPut("UChar", setPol, buf, 0)
    NumPut("UChar", newAC,  buf, 1)
    NumPut("UChar", newDC,  buf, 2)
    ret := 0
    ok := DllCall("kernel32\DeviceIoControl", "Ptr", h, "UInt", 0x0023049C,
                  "Ptr", buf, "UInt", 3, "Ptr", 0, "UInt", 0, "UInt*", &ret, "Ptr", 0, "Int")
    DllCall("kernel32\CloseHandle", "Ptr", h)
    return ok ? true : false
}

BrightnessStep(delta, *) {
    global LAST_TICK
    static lastTarget := -1
    static lastSetTick := 0

    now := A_TickCount
    if (now - LAST_TICK < 45)
        return
    LAST_TICK := now

    label := (delta < 0) ? "变暗" : "变亮"
    Log("按键 " label " 收到")

    t0 := A_TickCount
    policy := 0, ac := 0, dc := 0
    usedLcd := false
    try {
        if (LcdQueryRaw(&policy, &ac, &dc)) {
            hwCur := (policy = 1) ? ac : dc
            cur := (now - lastSetTick < 400 && lastTarget >= 0) ? lastTarget : hwCur
            nv := cur + delta
            nv := nv > 100 ? 100 : (nv < 0 ? 0 : nv)
            if (nv = cur) {
                lastTarget := nv
                lastSetTick := A_TickCount
                Log("按键 " label "：已在边界 " cur "，不动")
                return
            }
            if (LcdSetRaw(nv, policy, ac, dc)) {
                usedLcd := true
                lastTarget := nv
                lastSetTick := A_TickCount
                ShowBrightnessOSD()
                Log(Format("亮度 {1} → {2} [LCD]", cur, nv))
                return
            }
        }
        ; 自动回退 WMI（无 \\.\LCD 写权限时）
        wmi := GetWmi()
        hwCur := wmi.ExecQuery("SELECT CurrentBrightness FROM WmiMonitorBrightness").ItemIndex(0).CurrentBrightness
        cur := (now - lastSetTick < 400 && lastTarget >= 0) ? lastTarget : hwCur
        nv := cur + delta
        nv := nv > 100 ? 100 : (nv < 0 ? 0 : nv)
        if (nv = cur) {
            lastTarget := nv
            lastSetTick := A_TickCount
            Log("按键 " label "：已在边界 " cur "，不动")
            return
        }
        wmi.ExecQuery("SELECT * FROM WmiMonitorBrightnessMethods").ItemIndex(0).WmiSetBrightness(0, nv)
        lastTarget := nv
        lastSetTick := A_TickCount
        ShowBrightnessOSD()
        Log(Format("亮度 {1} → {2} [WMI]", cur, nv))
    } catch as e {
        if (!usedLcd)
            GetWmi(true)
        Log("出错：" e.Message)
    } finally {
        dt := A_TickCount - t0
        if (dt > 800 && !usedLcd) {
            GetWmi(true)
            Log("慢：这次处理花了 " dt "ms，已丢弃 WMI 缓存")
        }
    }
}

GetWmi(reset := false) {
    static cached := ""
    if (reset)
        cached := ""
    if (cached = "")
        cached := ComObjGet("winmgmts:\\.\root\wmi")
    return cached
}

; v4.0: 修复 ImmersiveShell (p) 与 IServiceProvider (sp) 的 COM 引用泄漏
ShowBrightnessOSD() {
    static fly := 0
    static VT_SHOW := 3

    if (fly) {
        try {
            if (DllCall(NumGet(NumGet(fly, "UPtr"), VT_SHOW * A_PtrSize, "UPtr"),
                        "Ptr", fly, "Int", 3, "UInt", 0, "Int") = 0)
                return true
        }
        try ObjRelease(fly)
        fly := 0
    }

    p := 0
    sp := 0
    try {
        DllCall("ole32\CoInitialize", "Ptr", 0)
        clsid  := GuidBuf("{C2F03A33-21F5-47FA-B4BB-156362A2F239}")
        iidUnk := GuidBuf("{00000000-0000-0000-C000-000000000046}")
        iidSP  := GuidBuf("{6D5140C1-7436-11CE-8034-00AA006009FA}")
        iidFly := GuidBuf("{41f9d2fb-7834-4ab6-8b1b-73e74064b465}")

        if (DllCall("ole32\CoCreateInstance", "Ptr", clsid, "Ptr", 0, "UInt", 0x17,
                    "Ptr", iidUnk, "Ptr*", &p, "Int") != 0 || !p)
            return false
        if (DllCall(NumGet(NumGet(p, "UPtr"), 0, "UPtr"),
                    "Ptr", p, "Ptr", iidSP, "Ptr*", &sp, "Int") != 0 || !sp)
            return false
        f := 0
        if (DllCall(NumGet(NumGet(sp, "UPtr"), 3 * A_PtrSize, "UPtr"),
                    "Ptr", sp, "Ptr", iidFly, "Ptr", iidFly, "Ptr*", &f, "Int") != 0 || !f)
            return false

        fly := f
        return DllCall(NumGet(NumGet(fly, "UPtr"), VT_SHOW * A_PtrSize, "UPtr"),
                       "Ptr", fly, "Int", 3, "UInt", 0, "Int") = 0
    } catch as e {
        Log("OSD 调用失败：" e.Message)
        return false
    } finally {
        if (sp)
            ObjRelease(sp)
        if (p)
            ObjRelease(p)
    }
}

GuidBuf(s) {
    b := Buffer(16)
    DllCall("ole32\CLSIDFromString", "WStr", s, "Ptr", b)
    return b
}

; ----------------------------- 开机自启 ----------------------------------
SyncStartup(want) {
    global BASE_DIR
    sub  := "Software\Microsoft\Windows\CurrentVersion\Run"
    name := "KeyboardBrightness"
    exe  := BASE_DIR "\" RegExReplace(A_ScriptName, "\.ahk$", ".exe")
    if (FileExist(exe))
        cmd := '"' exe '"'
    else
        cmd := '"' A_AhkPath '" "' A_ScriptFullPath '"'

    try {
        reg := ComObjGet("winmgmts:{impersonationLevel=impersonate}!\\.\root\default:StdRegProv")
    } catch {
        return
    }
    cur := ""
    try reg.GetStringValue(-2147483647, sub, name, &cur)

    if (want && cur != cmd) {
        if (reg.SetStringValue(-2147483647, sub, name, cmd) = 0)
            Log("已设为开机自启")
    } else if (!want && cur != "") {
        if (reg.DeleteValue(-2147483647, sub, name) = 0)
            Log("已取消开机自启")
    }
}

; ------------------------- 锁屏分身（SYSTEM，0% 空载 CPU） ------------------
CurrentPid() {
    return DllCall("kernel32\GetCurrentProcessId", "UInt")
}

SessionId() {
    sid := 0
    DllCall("kernel32\ProcessIdToSessionId", "UInt", CurrentPid(), "UInt*", &sid)
    return sid
}

DesktopName() {
    h := DllCall("user32\GetThreadDesktop", "UInt", DllCall("kernel32\GetCurrentThreadId", "UInt"), "Ptr")
    if (!h)
        return "?"
    buf := Buffer(512, 0)
    need := 0
    if DllCall("user32\GetUserObjectInformationW", "Ptr", h, "Int", 2, "Ptr", buf.Ptr, "UInt", buf.Size, "UInt*", &need, "Int")
        return StrGet(buf, "UTF-16")
    return "?"
}

LockState() {
    p := 0
    bytes := 0
    if !DllCall("wtsapi32\WTSQuerySessionInformationW", "Ptr", 0, "UInt", SessionId(), "Int", 25, "Ptr*", &p, "UInt*", &bytes, "Int")
        return "unknown"
    flags := NumGet(p, 16, "Int")
    DllCall("wtsapi32\WTSFreeMemory", "Ptr", p)
    return flags = 0 ? "locked" : "unlocked"
}

TakeMainMutex() {
    h := DllCall("kernel32\CreateMutexW", "Ptr", 0, "Int", 0, "WStr", "Local\KeyboardBrightnessMain", "Ptr")
    if (!h)
        return true
    if (A_LastError = 183) {
        DllCall("kernel32\CloseHandle", "Ptr", h)
        return false
    }
    return true
}

EnablePriv(name) {
    hTok := 0
    if !DllCall("advapi32\OpenProcessToken", "Ptr", -1, "UInt", 0x28, "Ptr*", &hTok, "Int")
        return false
    buf := Buffer(16, 0)
    NumPut("UInt", 1, buf, 0)
    ok1 := DllCall("advapi32\LookupPrivilegeValueW", "Ptr", 0, "WStr", name, "Ptr", buf.Ptr + 4, "Int")
    NumPut("UInt", 2, buf, 12)
    ok2 := ok1 ? DllCall("advapi32\AdjustTokenPrivileges", "Ptr", hTok, "Int", 0, "Ptr", buf.Ptr, "UInt", 0, "Ptr", 0, "Ptr", 0, "Int") : 0
    err := A_LastError
    DllCall("kernel32\CloseHandle", "Ptr", hTok)
    return ok2 && (err = 0)
}

; 返回 pidOut 和未关闭的进程句柄 hProcOut，供 RunBoot 用 WaitForSingleObject 阻塞等待
SpawnOnWinlogon(sessionId, &pidOut, &hProcOut) {
    hTok := 0
    hNew := 0
    pidOut := 0
    hProcOut := 0
    if !DllCall("advapi32\OpenProcessToken", "Ptr", -1, "UInt", 0x010B, "Ptr*", &hTok, "Int") {
        Log("  启动器：OpenProcessToken 失败 err=" A_LastError)
        return false
    }
    if !DllCall("advapi32\DuplicateTokenEx", "Ptr", hTok, "UInt", 0x02000000, "Ptr", 0, "Int", 1, "Int", 1, "Ptr*", &hNew, "Int") {
        Log("  启动器：DuplicateTokenEx 失败 err=" A_LastError)
        DllCall("kernel32\CloseHandle", "Ptr", hTok)
        return false
    }
    sidBuf := Buffer(4, 0)
    NumPut("UInt", sessionId, sidBuf, 0)
    if !DllCall("advapi32\SetTokenInformation", "Ptr", hNew, "Int", 12, "Ptr", sidBuf.Ptr, "UInt", 4, "Int") {
        Log("  启动器：SetTokenInformation 失败 err=" A_LastError)
        DllCall("kernel32\CloseHandle", "Ptr", hNew)
        DllCall("kernel32\CloseHandle", "Ptr", hTok)
        return false
    }

    cmd := '"' A_AhkPath '" "' A_ScriptFullPath '" --lock'
    cmdBuf := Buffer(StrPut(cmd, "UTF-16"), 0)
    StrPut(cmd, cmdBuf, "UTF-16")

    si := Buffer(104, 0)
    NumPut("UInt", 104, si, 0)
    deskBuf := Buffer(StrPut("WinSta0\Winlogon", "UTF-16"), 0)
    StrPut("WinSta0\Winlogon", deskBuf, "UTF-16")
    NumPut("Ptr", deskBuf.Ptr, si, 16)
    pi := Buffer(24, 0)

    ok := DllCall("advapi32\CreateProcessAsUserW", "Ptr", hNew, "Ptr", 0, "Ptr", cmdBuf.Ptr, "Ptr", 0, "Ptr", 0, "Int", 0, "UInt", 0, "Ptr", 0, "Ptr", 0, "Ptr", si.Ptr, "Ptr", pi.Ptr, "Int")
    err := A_LastError
    if (ok) {
        hProcOut := NumGet(pi, 0, "Ptr")
        pidOut   := NumGet(pi, 16, "UInt")
        DllCall("kernel32\CloseHandle", "Ptr", NumGet(pi, 8, "Ptr"))  ; 仅关闭 hThread
    } else {
        Log("  启动器：CreateProcessAsUserW 失败 err=" err)
    }
    DllCall("kernel32\CloseHandle", "Ptr", hNew)
    DllCall("kernel32\CloseHandle", "Ptr", hTok)
    return ok ? true : false
}

; v4.0 --boot：使用 WaitForSingleObject 内核阻塞等待，平躺 0% CPU
RunBoot() {
    A_IconHidden := true
    Log("启动器（--boot v4.0）启动  session=" SessionId())
    for p in ["SeTcbPrivilege", "SeAssignPrimaryTokenPrivilege", "SeIncreaseQuotaPrivilege", "SeImpersonatePrivilege"]
        EnablePriv(p)
    loop {
        sid := DllCall("kernel32\WTSGetActiveConsoleSessionId", "UInt")
        if (sid = 0xFFFFFFFF || sid = 0) {
            Sleep(2000)
            continue
        }
        pid := 0
        hProc := 0
        if (!SpawnOnWinlogon(sid, &pid, &hProc)) {
            Sleep(2000)
            continue
        }
        Log("锁屏分身已启动  pid=" pid "  会话=" sid "  桌面=Winlogon")
        if (hProc) {
            DllCall("kernel32\WaitForSingleObject", "Ptr", hProc, "UInt", 0xFFFFFFFF, "UInt")
            DllCall("kernel32\CloseHandle", "Ptr", hProc)
        }
        Log("锁屏分身退出（pid=" pid "），1.5 秒后重拉")
        Sleep(1500)
    }
}

; v4.0 --lock：事件驱动 WTSRegisterSessionNotification（0% 空载 CPU）
RunLock() {
    global LOCK_LAST_STATE
    A_IconHidden := true
    Log("锁屏分身启动（v4.0）  session=" SessionId() "  desktop=" DesktopName() "  user=" A_UserName)
    BuildLockHotkeys()

    evtOk := DllCall("wtsapi32\WTSRegisterSessionNotification", "Ptr", A_ScriptHwnd, "UInt", 0, "Int")
    if (evtOk) {
        OnMessage(0x02B1, OnLockSessionChange)
        Log("锁屏分身：事件驱动监听已就绪（0% 空载轮询）")
    } else {
        Log("锁屏分身：事件注册失败，启用 1500ms 低频回退轮询")
        LOCK_LAST_STATE := LockState()
        SetTimer(LockPollFallback, 1500)
    }

    ; 启动时查一次，覆盖冷开机锁屏界面
    if (LockState() = "locked")
        StartLockAcquire()
}

OnLockSessionChange(wParam, lParam, msg, hwnd) {
    if (wParam = 7) {                   ; WTS_SESSION_LOCK
        StartLockAcquire()
    } else if (wParam = 8 || wParam = 5 || wParam = 6) { ; UNLOCK / LOGON / LOGOFF
        SetTimer(TryLockAcquireTick, 0)
        LockRelease(true)
    }
    return 0
}

LockPollFallback() {
    global LOCK_LAST_STATE
    st := LockState()
    if (st = LOCK_LAST_STATE)
        return
    LOCK_LAST_STATE := st
    if (st = "locked") {
        StartLockAcquire()
    } else {
        SetTimer(TryLockAcquireTick, 0)
        LockRelease(true)
    }
}

BuildLockHotkeys() {
    global CFG, HOTKEYS
    HOTKEYS := []
    pairs := [["dim", CFG.Dim], ["bright", CFG.Bright]]
    seen := Map()
    for p in pairs {
        expr := KeyExpr(p[2])
        if (expr = "" || seen.Has(StrUpper(expr)))
            continue
        seen[StrUpper(expr)] := true
        delta := (p[1] = "dim") ? -CFG.Step : CFG.Step
        try {
            Hotkey(expr, BrightnessStep.Bind(delta), "Off")
            HOTKEYS.Push(expr)
        } catch as e {
            Log("锁屏热键创建失败 " expr "：" e.Message)
        }
    }
}

StartLockAcquire() {
    global LOCK_ACQ_LEFT, HOTKEYS
    if (HOTKEYS.Length = 0)
        BuildLockHotkeys()
    if (HOTKEYS.Length = 0)
        return
    LOCK_ACQ_LEFT := 35                 ; 35 × 150ms ≈ 5.25s 有界重试
    SetTimer(TryLockAcquireTick, 150)
    TryLockAcquireTick()
}

TryLockAcquireTick() {
    global HOTKEYS, LOCK_ACQ_LEFT, LOCK_HOTKEYS_ON, CFG
    if (!IsKeyboardPresent()) {
        SetTimer(TryLockAcquireTick, 0)
        return
    }
    ok := true
    for expr in HOTKEYS {
        try Hotkey(expr, "On")
        catch {
            ok := false
            break
        }
    }
    if (ok) {
        SetTimer(TryLockAcquireTick, 0)
        LOCK_HOTKEYS_ON := true
        Log("锁屏热键就绪：" CFG.Dim " / " CFG.Bright "  步长 " CFG.Step)
        return
    }
    LOCK_ACQ_LEFT -= 1
    if (LOCK_ACQ_LEFT <= 0) {
        SetTimer(TryLockAcquireTick, 0)
        LockRelease(false)
        Log("锁屏热键注册超时（主程序可能还占着）")
    }
}

LockRelease(doLog := false) {
    global HOTKEYS, LOCK_HOTKEYS_ON
    wasOn := LOCK_HOTKEYS_ON
    for expr in HOTKEYS {
        try Hotkey(expr, "Off")
    }
    LOCK_HOTKEYS_ON := false
    if (doLog && wasOn)
        Log("解锁 → 锁屏热键已释放")
}

; ------------------------------- 日志 ------------------------------------
QuietError(err, mode) {
    Log("内部错误：" err.Message "（" err.File " 第 " err.Line " 行）")
    return true
}

Log(text) {
    global LOG_FILE, LOG_MAX, CFG
    try {
        if (IsSet(CFG) && !CFG.DoLog)
            return
        if (FileExist(LOG_FILE) && FileGetSize(LOG_FILE) > LOG_MAX)
            FileDelete(LOG_FILE)
        FileAppend(FormatTime(, "MM-dd HH:mm:ss") "  " text "`n", LOG_FILE, "UTF-8")
    }
}
