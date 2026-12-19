#Requires AutoHotkey v2.0
#SingleInstance Off
; ============================================================================
;  键盘亮度调节  v3.5
;
;  作用：把键盘上任意两个键变成「屏幕变暗 / 变亮」，
;        并按 Windows 原生样式弹出亮度条；锁屏（含登录界面）时也能用。
;
;  v3.2 相对 v3.1 的改动（都是冲着「锁屏解锁后按键没反应」去的）：
;    1. 监听会话事件，解锁后自动重装键盘钩子，并把 WMI 预热一遍
;    2. 每次按键先记一行「收到」，再记结果 —— 下次再失灵，日志能说清
;       到底是钩子没收到，还是收到了但卡在调亮度那一步
;    3. 调亮度超过 800ms 就丢弃 WMI 缓存，下次重建连接
;    4. 亮度已经在 0 或 100 时也记一行，不再静默返回
;
;  v3.3 相对 v3.2 的改动（真修「解锁/登录后按了没反应」）：
;    1. 热键去掉 * 前缀，改走 Windows 的 RegisterHotKey。
;       这是根因修复 —— 钩子会随锁屏被系统摘掉且不自动装回，
;       RegisterHotKey 由系统在消息层面派发，不存在这个问题。
;    2. AfterUnlock 里改用 InstallKeybdHook(true, true) 真正重装钩子
;       （v3.2 的 Suspend 切换并不保证重装，实测一直没修好）。
;       现在热键不依赖钩子了，这一步只作为兜底保留。
;    3. 补上 WTS_SESSION_LOGON(0x5) 监听 —— 冷启动登录走的是这个事件，
;       v3.2 只听 LOCK/UNLOCK，「刚开机刚登录」根本没被处理。
;    4. 解锁/登录后的重装延迟从 1.2 秒拉到 15 秒：登录阶段系统负载高，
;       太早重装容易被再摘一次。
;
;  这个文件是程序本体，不要改它。
;  想换按键、改步长、改设置 —— 全部在 配置.ini 里改。
;
;  v3.4 相对 v3.3 的改动（让锁屏时也能调亮度）：
;    锁屏界面是另一个安全桌面（Winlogon），普通桌面上的热键收不到那边的按键，
;    而且 RegisterHotKey 的占用是整个会话共享的（实测 1409 已被占用）。
;    所以：锁屏时本脚本把 vkB2/vkB1 让出来，由 SYSTEM 级别的「锁屏助手」
;    （锁屏守护.ahk，挂在 Winlogon 桌面）接手；解锁后本脚本再收回来。
;    1. 收到「会话已锁定」→ 立刻释放热键；
;    2. 收到「已解锁 / 已登录」→ 立刻回抢（每 300ms 试一次，最多约 9 秒）。
;
;  v3.5 相对 v3.4 的改动（把「锁屏也能调亮度」收进同一个程序）：
;    锁屏是另一个桌面（Winlogon），只有 SYSTEM 进得去；热键只能挂在当前
;    桌面才收得到。所以同一份脚本自己认身份，共用一个 exe、一份配置：
;      正常启动（双击 / 开机自启）   → 主程序：托盘、热键、锁屏让键、解锁收回
;      --boot（开机 SYSTEM 任务拉起）→ 启动器：把 --lock 实例放进 Winlogon 桌面，挂了重拉
;      --lock（SYSTEM，Winlogon 桌面）→ 锁屏分身：锁屏时收两个亮度键，解锁就放键
;    1. 新增 RunBoot / SpawnOnWinlogon / RunLock / LockAcquire / LockRelease；
;    2. 单实例不再靠 #SingleInstance（分身同脚本会互相顶掉），改命名互斥量，
;       且只拦正常角色；
;    3. 启动后立刻走一遍回抢：开机登录那一下锁屏分身可能还占着键几百毫秒。
; ============================================================================

APP_NAME := "键盘亮度调节"
APP_VER  := "3.5"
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

global CFG          := LoadConfig()
global HOTKEYS      := []           ; 已注册的热键表达式
global MAPPING_ON   := ""
global CAPTURED_VK  := 0
global LAST_TICK    := 0
global REACQ_LEFT   := 0           ; 解锁后回抢热键的剩余尝试次数
global SELFTEST     := (A_Args.Length > 0 && A_Args[1] = "--selftest")

; ---------- 角色分流：同一份脚本的三种身份（见文件头 v3.5 说明） ----------
if (A_Args.Length >= 1 && A_Args[1] = "--boot") {
    try RunBoot()
    catch as e {
        Log("启动器异常：" e.Message "（第 " e.Line " 行）")
    }
    ExitApp
}
if (A_Args.Length >= 1 && A_Args[1] = "--lock") {
    try RunLock()
    catch as e {
        Log("锁屏分身异常：" e.Message "（第 " e.Line " 行）")
    }
    ExitApp
}

; 正常主程序只允许一份。以前靠 #SingleInstance Force，现在 --lock / --boot
; 是同一份脚本，不能按脚本判重，所以自己占一个命名互斥量。
if (!SELFTEST && !TakeMainMutex())
    ExitApp

A_IconTip := APP_NAME "  v" APP_VER

; ------------------------------- 启动 ------------------------------------
; 优先级抬到 AboveNormal：钩子回调要靠它及时返回，系统才不会把它摘掉。
try ProcessSetPriority("AboveNormal")

LearnMissingKeys()                  ; 配置里写了 ? 就先抓键
RegisterMapping()
; 自检跑在临时目录里，绝不能让它把注册表里的自启路径改到临时目录去
if (!SELFTEST)
    SyncStartup(CFG.Autostart)
RefreshDeviceState()
; 开机刚登录那一下，锁屏分身可能还占着热键几百毫秒（它看到解锁要 200~300ms 才放手）。
; 这里立刻起一遍回抢，把「刚登录按了没反应」的窗口期也盖住。
if (MAPPING_ON && !SELFTEST)
    StartReacquireHotkeys()
InitSessionWatch()                  ; 锁屏解锁 → 自动重装钩子
OnMessage(0x0219, OnDeviceChange)   ; WM_DEVICECHANGE：插拔键盘时重新判断
Log("启动  v" APP_VER "   变暗=" CFG.Dim "   变亮=" CFG.Bright "   步长=" CFG.Step)

if (SELFTEST) {
    Log("自检通过   热键 " HOTKEYS.Length " 个")
    ExitApp
}

; ------------------------------- 配置 ------------------------------------
; 不用系统自带的 IniRead：它按系统 ANSI 编码读，配置文件里的中文键名会读不出来。
; 这里自己按 UTF-8 解析，读写都统一。
ReadCfgText() {
    global CFG_FILE
    try {
        txt := FileRead(CFG_FILE, "UTF-8")
        ; 有人会用老编辑器把文件存成 ANSI(GBK)，中文键名随即变乱码、整份配置静默失效。
        ; 这时按 GBK 再读一遍——不算修复，只为了不让「改了没反应」这种事无声发生。
        if (!InStr(txt, "[按键]")) {
            alt := FileRead(CFG_FILE, "CP936")
            if (InStr(alt, "[按键]"))
                return alt
        }
        return txt
    }
    return ""
}

; 从配置文本里取值：先找 [段名]，再找 键=值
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

; 把某个键的值写回配置文件，其余内容原样保留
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
    global CFG_FILE
    txt := ReadCfgText()
    c := {}
    c.Dim       := GetIni("按键", "变暗", "MediaStop", txt)
    c.Bright    := GetIni("按键", "变亮", "MediaPrev", txt)
    ; 步长是人手填的，填成「五」或者留空都有可能。先验再转，别让它把启动搞崩。
    sStep       := GetIni("亮度", "步长", "5", txt)
    c.Step      := IsInteger(sStep) ? Integer(sStep) : 5
    if (c.Step < 1 || c.Step > 50)
        c.Step := 5
    c.DevID     := GetIni("设备", "键盘ID", "", txt)
    c.Autostart := GetIni("其他", "开机自启", "否", txt) = "是"
    c.DoLog     := GetIni("其他", "记日志", "是", txt) = "是"
    return c
}

; 把配置里的键名翻译成 AutoHotkey 的热键写法
;
; v3.3 改动：去掉了 "*" 前缀。
;   带 * 的写法强制走「低级键盘钩子」，钩子挂在桌面上，锁屏/登录时会被系统摘掉，
;   而且摘掉之后 AHK 不会自己装回来 —— 这就是「解锁后按了没反应、点一下任务栏才好」
;   的真凶（点任务栏只是碰巧触发重装，不是修复）。
;   不带 * 时，AHK 改用 Windows 自己的 RegisterHotKey，由系统在消息层面派发，
;   锁屏解锁不会丢，也不需要重装任何东西。
;   代价：全局独占。实测 vkB1 / vkB2 在本机注册成功、注入能触发，没被别的程序占。
KeyExpr(name) {
    global ALIAS
    if (name = "")
        return ""
    if (ALIAS.Has(name))
        return "vk" Format("{:02X}", ALIAS[name])
    return name                     ; 其余交给 AutoHotkey 自己的语法
}

; 反查：虚拟键码 -> 写回配置用的名字
VkToName(vk) {
    global ALIAS
    for k, v in ALIAS
        if (v = vk)
            return k
    if (vk >= 0x70 && vk <= 0x87)   ; F1 - F24
        return "F" (vk - 0x6F)
    if ((vk >= 0x30 && vk <= 0x39) || (vk >= 0x41 && vk <= 0x5A))
        return Chr(vk)
    return Format("vk{:02X}", vk)   ; 兜底：AutoHotkey 认这种写法
}

; ----------------------------- 按键学习 ----------------------------------
LearnMissingKeys() {
    global CFG
    if (CFG.Dim = "?") {
        vk := WaitForKey("现在设置「变暗」键")
        if (vk) {
            CFG.Dim := VkToName(vk)
            txt := SetIniValue("变暗", CFG.Dim, ReadCfgText())
            SaveCfgText(txt)
            Log("学习：变暗 = " CFG.Dim)
        }
    }
    if (CFG.Bright = "?") {
        vk := WaitForKey("现在设置「变亮」键")
        if (vk) {
            CFG.Bright := VkToName(vk)
            txt := SetIniValue("变亮", CFG.Bright, ReadCfgText())
            SaveCfgText(txt)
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
    ; 修饰键单独按下不算，等真正的功能键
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
        ; 两个动作填成同一个键的话，后注册的会把前一个悄悄顶掉，
        ; 表现是「变暗失灵」而没有任何报错。当场记一笔，别让人去猜。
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

IsKeyboardPresent() {
    global CFG
    if (CFG.DevID = "")
        return true                 ; 没指定键盘 = 任何键盘都生效
    try {
        svc := ComObjGet("winmgmts:\\.\root\cimv2")
        q := "SELECT DeviceID FROM Win32_PnPEntity WHERE DeviceID LIKE '%" CFG.DevID "%'"
        for item in svc.ExecQuery(q)
            return true
        return false
    } catch {
        return true                 ; 查询失败不等于没插，宁可多响应一次
    }
}

OnDeviceChange(wParam, lParam, msg, hwnd) {
    if (wParam = 0x8000 || wParam = 0x8004)
        SetTimer(RefreshDeviceState, -800)
    return 0
}

; --------------------------- 会话事件（锁屏/解锁） -------------------------
; 键盘钩子是挂在「桌面」上的东西。锁屏那一下桌面切走，钩子就跟着沉了；
; 解锁回来时系统不一定帮你重新挂上。表现就是「刚解锁怎么按都没反应，
; 过一会儿、点几个窗口才好」——不是程序死了，是钩子还浮在旧桌面上。
; 所以这里收 WTS 的会话通知，解锁后主动重装一次钩子，并把 WMI 预热掉：
; 解锁后第一次 WMI 查询常常要卡好几秒，卡在按键回调里就等于按键失灵。
InitSessionWatch() {
    try {
        ok := DllCall("Wtsapi32\WTSRegisterSessionNotification", "Ptr", A_ScriptHwnd, "UInt", 0)
        if (ok)
            OnMessage(0x02B1, OnSessionChange)   ; WM_WTSSESSION_CHANGE
        else
            Log("会话通知注册失败，解锁后不会自动重建钩子")
    } catch as e {
        Log("会话通知异常：" e.Message)
    }
}

OnSessionChange(wParam, lParam, msg, hwnd) {
    if (wParam = 7) {                   ; WTS_SESSION_LOCK
        Log("会话已锁定 → 让出热键给锁屏助手")
        SetTimer(AfterUnlock, 0)        ; 万一是刚解锁十几秒内又锁了，取消待执行的兜底
        ReleaseHotkeys()
    } else if (wParam = 8) {            ; WTS_SESSION_UNLOCK
        Log("会话已解锁 → 15 秒后重装钩子，并立刻收回热键")
        SetTimer(AfterUnlock, -15000)
        StartReacquireHotkeys()
    } else if (wParam = 5) {            ; WTS_SESSION_LOGON
        ; v3.2 漏了这个：冷启动登录走的是 LOGON，不是 UNLOCK，
        ; 所以「刚开机刚登录那一下按了没反应」根本没被处理过。
        Log("会话已登录 → 15 秒后重装钩子，并立刻收回热键")
        SetTimer(AfterUnlock, -15000)
        StartReacquireHotkeys()
    }
    return 0
}

; 锁屏时把热键注销掉。RegisterHotKey 的占用是会话级的，不释放的话
; 锁屏助手在 Winlogon 桌面上就注册不上（ERROR_HOTKEY_ALREADY_REGISTERED）。
ReleaseHotkeys() {
    global HOTKEYS
    SetTimer(TryReacquireHotkeys, 0)
    for expr in HOTKEYS {
        try Hotkey(expr, "Off")
    }
    Log("热键已释放")
}

; 解锁/登录后把热键抢回来。刚解锁那一下锁屏助手可能还没松手，所以要试几次。
StartReacquireHotkeys() {
    global REACQ_LEFT
    REACQ_LEFT := 30                    ; 30 × 300ms ≈ 9 秒
    SetTimer(TryReacquireHotkeys, 300)
    TryReacquireHotkeys()
}

TryReacquireHotkeys() {
    global HOTKEYS, MAPPING_ON, REACQ_LEFT
    if (!MAPPING_ON) {                  ; 键盘不在位就不抢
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

AfterUnlock() {
    global HOTKEYS, MAPPING_ON
    ; 用户自己在托盘菜单里暂停过，就别擅自解除他的暂停
    if (A_IsSuspended) {
        Log("处于暂停状态，跳过重建")
        return
    }
    ; 1) 重装钩子。
    ;    v3.2 用的是 Suspend(true)/Suspend(false)，官方文档并不保证它会重装钩子，
    ;    实测也一直没能修好这个 bug。这里换成 InstallKeybdHook(true, true)：
    ;    第二个参数 Force=true 才是「先卸载再重装」，
    ;    文档原话是「如果系统因程序无响应而停止调用钩子，重新安装可能会让它恢复工作」。
    ;    v3.3 起热键走 RegisterHotKey、不依赖钩子了，这一步只是兜底，不做也不影响按键。
    try {
        InstallKeybdHook(true, true)
    } catch as e {
        Log("重装钩子失败：" e.Message)
    }
    ; 2) 热键状态可能跟着丢了，按当前设备状态重新挂一遍
    for expr in HOTKEYS {
        try Hotkey(expr, MAPPING_ON ? "On" : "Off")
    }
    ; 3) 预热 WMI，把慢的那一次消化在这里，别让它落进按键回调
    try {
        cur := GetWmi().ExecQuery("SELECT CurrentBrightness FROM WmiMonitorBrightness").ItemIndex(0).CurrentBrightness
        Log("解锁预热完成   当前亮度 " cur)
    } catch as e {
        GetWmi(true)
        Log("解锁预热失败：" e.Message)
    }
}

; ------------------------------- 亮度 ------------------------------------
BrightnessStep(delta, *) {
    global CFG, LAST_TICK
    ; 按住不放时系统会连续发键（F 键尤其明显），挡掉 45ms 内的连发。
    ; 人手再快也要 60ms 以上，不会误伤正常连按。
    now := A_TickCount
    if (now - LAST_TICK < 45)
        return
    LAST_TICK := now

    ; 先记「收到」：万一后面卡住或抛错，日志也能证明钩子这一环是通的。
    label := (delta < 0) ? "变暗" : "变亮"
    Log("按键 " label " 收到")

    t0 := A_TickCount
    try {
        wmi := GetWmi()
        cur := wmi.ExecQuery("SELECT CurrentBrightness FROM WmiMonitorBrightness").ItemIndex(0).CurrentBrightness
        nv := cur + delta
        nv := nv > 100 ? 100 : (nv < 0 ? 0 : nv)
        if (nv = cur) {
            ; v3.1 这里直接 return，什么都不留。用户以为坏了，日志也看不出来。
            Log("按键 " label "：已在边界 " cur "，不动")
            return
        }
        wmi.ExecQuery("SELECT * FROM WmiMonitorBrightnessMethods").ItemIndex(0).WmiSetBrightness(1, nv)
        ShowBrightnessOSD()
        Log(Format("亮度 {1} → {2}", cur, nv))
    } catch as e {
        GetWmi(true)                    ; 连接可能已经废了，丢掉重建
        Log("出错：" e.Message)
    } finally {
        dt := A_TickCount - t0
        if (dt > 800) {
            GetWmi(true)                ; 慢过一次就换新连接，别让下次继续慢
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

; 调 Windows Shell 里那个没公开的 FlyoutController，让系统自己弹亮度条。
; 路子：ImmersiveShell → IServiceProvider::QueryService → FlyoutController
ShowBrightnessOSD() {
    static fly := 0
    static VT_SHOW := 3

    if (fly) {
        try {
            if (DllCall(NumGet(NumGet(fly, "UPtr"), VT_SHOW * A_PtrSize, "UPtr"),
                        "Ptr", fly, "Int", 3, "UInt", 0, "Int") = 0)
                return true
        }
        fly := 0
    }

    try {
        DllCall("ole32\CoInitialize", "Ptr", 0)
        clsid  := GuidBuf("{C2F03A33-21F5-47FA-B4BB-156362A2F239}")
        iidUnk := GuidBuf("{00000000-0000-0000-C000-000000000046}")
        iidSP  := GuidBuf("{6D5140C1-7436-11CE-8034-00AA006009FA}")
        iidFly := GuidBuf("{41f9d2fb-7834-4ab6-8b1b-73e74064b465}")

        p := 0
        if (DllCall("ole32\CoCreateInstance", "Ptr", clsid, "Ptr", 0, "UInt", 0x17,
                    "Ptr", iidUnk, "Ptr*", &p, "Int") != 0)
            return false
        sp := 0
        if (DllCall(NumGet(NumGet(p, "UPtr"), 0, "UPtr"),
                    "Ptr", p, "Ptr", iidSP, "Ptr*", &sp, "Int") != 0)
            return false
        f := 0
        if (DllCall(NumGet(NumGet(sp, "UPtr"), 3 * A_PtrSize, "UPtr"),
                    "Ptr", sp, "Ptr", iidFly, "Ptr", iidFly, "Ptr*", &f, "Int") != 0)
            return false

        fly := f
        return DllCall(NumGet(NumGet(fly, "UPtr"), VT_SHOW * A_PtrSize, "UPtr"),
                       "Ptr", fly, "Int", 3, "UInt", 0, "Int") = 0
    } catch as e {
        Log("OSD 调用失败：" e.Message)
        return false
    }
}

GuidBuf(s) {
    b := Buffer(16)
    DllCall("ole32\CLSIDFromString", "WStr", s, "Ptr", b)
    return b
}

; ----------------------------- 开机自启 ----------------------------------
; 不用 RegWrite：这个版本的引擎对它的参数校验有毛病，写不进去。
; 改用 WMI 的注册表接口，行为稳定，而且不用起子进程。
SyncStartup(want) {
    global BASE_DIR
    sub  := "Software\Microsoft\Windows\CurrentVersion\Run"
    name := "KeyboardBrightness"
    exe  := BASE_DIR "\" RegExReplace(A_ScriptName, "\.ahk$", ".exe")
    if (!FileExist(exe))
        exe := A_AhkPath
    cmd := '"' exe '"'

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

; ------------------------- 锁屏分身（SYSTEM） ------------------------------
; 下面这些只在 --boot / --lock 两个身份里跑，正常主程序不碰。
; 2026-12-19 真机验证通过：进 Winlogon 桌面 → 注册 vkB2/vkB1 → 收键调亮度 →
; 弹亮度条 → 解锁退出，全链路 OK（探针日志见 lockprobe\probe.log）。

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

; 当前会话是不是锁屏状态。WTSSessionInfoEx 的 SessionFlags：0=已锁 1=未锁（Win11）。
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
    if (A_LastError = 183) {            ; ERROR_ALREADY_EXISTS：已经有一份主程序
        DllCall("kernel32\CloseHandle", "Ptr", h)
        return false
    }
    return true                         ; 句柄不关，进程退出时系统自动释放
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

; 把同一脚本以 SYSTEM + 指定会话 + Winlogon 桌面启动。成功返回 true 并写出 pid。
SpawnOnWinlogon(sessionId, &pidOut) {
    hTok := 0
    hNew := 0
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
        pidOut := NumGet(pi, 16, "UInt")
        DllCall("kernel32\CloseHandle", "Ptr", NumGet(pi, 0, "Ptr"))
        DllCall("kernel32\CloseHandle", "Ptr", NumGet(pi, 8, "Ptr"))
    } else {
        Log("  启动器：CreateProcessAsUserW 失败 err=" err)
    }
    DllCall("kernel32\CloseHandle", "Ptr", hNew)
    DllCall("kernel32\CloseHandle", "Ptr", hTok)
    return ok
}

; --boot：开机被 SYSTEM 任务拉起。把 --lock 分身放进 Winlogon 桌面，并盯着它，退出就重拉。
RunBoot() {
    A_IconHidden := true
    Log("启动器（--boot）启动  session=" SessionId())
    for p in ["SeTcbPrivilege", "SeAssignPrimaryTokenPrivilege", "SeIncreaseQuotaPrivilege", "SeImpersonatePrivilege"]
        EnablePriv(p)
    loop {
        sid := DllCall("kernel32\WTSGetActiveConsoleSessionId", "UInt")
        if (sid = 0xFFFFFFFF || sid = 0) {
            Sleep(1000)
            continue
        }
        pid := 0
        if (!SpawnOnWinlogon(sid, &pid)) {
            Sleep(1000)
            continue
        }
        Log("锁屏分身已启动  pid=" pid "  会话=" sid "  桌面=Winlogon")
        while (ProcessExist(pid))
            Sleep(2000)
        Log("锁屏分身退出（pid=" pid "），2 秒后重拉")
        Sleep(2000)
    }
}

; --lock：常驻 Winlogon 桌面的锁屏分身。锁屏→抢注册两个亮度键；解锁→放手等下次。
RunLock() {
    A_IconHidden := true
    Log("锁屏分身启动  session=" SessionId() "  desktop=" DesktopName() "  user=" A_UserName)
    loop {
        while (LockState() != "locked")
            Sleep(300)
        if (!IsKeyboardPresent()) {
            Sleep(2000)
            continue
        }
        if (LockAcquire()) {
            Log("锁屏热键就绪：" CFG.Dim " / " CFG.Bright "  步长 " CFG.Step)
            while (LockState() == "locked")
                Sleep(200)
            LockRelease()
            Log("解锁 → 锁屏热键已释放")
        } else {
            Sleep(2000)
        }
    }
}

; 给锁屏桌面注册两个亮度键。主程序刚让出来时可能差几十毫秒，所以边试边等。
LockAcquire() {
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
    if (HOTKEYS.Length = 0)
        return false
    t0 := A_TickCount
    loop {
        ok := true
        for expr in HOTKEYS {
            try Hotkey(expr, "On")
            catch {
                ok := false
            }
        }
        if (ok)
            return true
        if (A_TickCount - t0 > 8000) {
            LockRelease()
            Log("锁屏热键注册超时（主程序可能还占着）")
            return false
        }
        Sleep(150)
    }
}

LockRelease() {
    global HOTKEYS
    for expr in HOTKEYS {
        try Hotkey(expr, "Off")
    }
}

; ------------------------------- 日志 ------------------------------------
QuietError(err, mode) {
    Log("内部错误：" err.Message "（" err.File " 第 " err.Line " 行）")
    return true                     ; true = 已处理，不再弹窗
}

Log(text) {
    global LOG_FILE, LOG_MAX, CFG
    ; 这个函数在配置还没读出来的时候就会被调用（启动期出错），自己得能扛住。
    try {
        if (IsSet(CFG) && !CFG.DoLog)
            return
        if (FileExist(LOG_FILE) && FileGetSize(LOG_FILE) > LOG_MAX)
            FileDelete(LOG_FILE)
        FileAppend(FormatTime(, "MM-dd HH:mm:ss") "  " text "`n", LOG_FILE, "UTF-8")
    }
}
