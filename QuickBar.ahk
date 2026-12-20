#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent
SetWorkingDir(A_ScriptDir)

; =====================================================================
; QuickBar — 悬浮快捷控制条
;   音量静音 / 音频输出切换 / 音频输入切换 / Wi-Fi / 蓝牙 / 通知 / 更多
;   全局热键 Win+\   显示或隐藏
;   按住左侧拖动柄可移动，位置自动记忆
; =====================================================================

INI_PATH := A_ScriptDir "\QuickBar.ini"
BG       := "2B2B2B"
BG_HOVER := "3D3D3D"
FG       := "E8E8E8"
FONT_UI  := "Microsoft YaHei UI"
FONT_ICON := "Segoe MDL2 Assets"

; 进程声明为 Per-Monitor V2 DPI 感知，避免 125%/200% 缩放下文字发虚
try DllCall("SetProcessDpiAwarenessContext", "ptr", -4)
try DllCall("SetThreadDpiAwarenessContext", "ptr", -4)

; 按“控制条所在显示器”的 DPI 换算界面尺寸：
; AHK 内部按系统 DPI 缩放，这里再补上目标屏与系统 DPI 的差值，
; 使控制条在各屏上物理尺寸一致、且不被系统位图拉伸（文字清晰）
UI_DPI := 0
try {
    ix := Integer(IniRead(INI_PATH, "bar", "x", "0"))
    iy := Integer(IniRead(INI_PATH, "bar", "y", "0"))
    hMon := DllCall("MonitorFromPoint", "int64", (iy << 32) | (ix & 0xFFFFFFFF), "uint", 2, "ptr")
    dpiX := 96, dpiY := 96
    DllCall("Shcore\GetDpiForMonitor", "ptr", hMon, "int", 0, "uint*", &dpiX, "uint*", &dpiY)
    UI_DPI := dpiX
}
F := (UI_DPI >= 96) ? UI_DPI / A_ScreenDPI : 1
sc(n) => Round(n * F)

BAR_W := sc(610)
BAR_H := sc(36)

A_IconTip := "QuickBar 快捷控制条"

; ---------------------------------------------------------------------
; 音频设备（MMDeviceEnumerator + IPolicyConfig，全部走系统原生接口）
; ---------------------------------------------------------------------
class Aud {
    static CLSID_MMDE := "{BCDE0395-E52F-467C-8E3D-C4579291692E}"
    static IID_MMDE   := "{A95664D2-9614-4F35-A746-DE8DB63617E6}"
    static CLSID_POL  := "{870af99c-171d-4f9e-af0d-e63df40c2bc9}"
    static IID_POL    := "{f8679f50-850a-41cf-9c72-430f290290c8}"
    static _pol := ""
    static _pk  := 0

    static Policy() {
        if (Aud._pol = "")
            Aud._pol := ComObject(Aud.CLSID_POL, Aud.IID_POL)
        return Aud._pol
    }

    static Pkey() {
        if (Aud._pk = 0) {
            b := Buffer(20, 0)
            NumPut("UInt", 0xA45C254E, b, 0)
            NumPut("UShort", 0xDF1C, b, 4)
            NumPut("UShort", 0x4EFD, b, 6)
            for i, v in [0x80, 0x20, 0x67, 0xD1, 0x46, 0xA8, 0x50, 0xE0]
                NumPut("UChar", v, b, 7 + i)
            NumPut("UInt", 14, b, 16)
            Aud._pk := b
        }
        return Aud._pk
    }

    ; flow: 0 = 播放设备, 1 = 录音设备
    static List(flow) {
        enum := ComObject(Aud.CLSID_MMDE, Aud.IID_MMDE)
        pColl := 0
        ComCall(3, enum, "int", flow, "uint", 1, "ptr*", &pColl)   ; 1 = 仅已启用设备
        coll := ComValue(13, pColl)
        cnt := 0
        ComCall(3, coll, "uint*", &cnt)
        res := []
        loop cnt {
            pDev := 0
            ComCall(4, coll, "uint", A_Index - 1, "ptr*", &pDev)
            dev := ComValue(13, pDev)
            pId := 0
            ComCall(5, dev, "ptr*", &pId)
            try deviceId := StrGet(pId, "UTF-16")
            finally DllCall("ole32\CoTaskMemFree", "ptr", pId)
            res.Push({ id: deviceId, name: Aud.FriendlyName(dev) })
        }
        return res
    }

    static FriendlyName(dev) {
        pStore := 0
        ComCall(4, dev, "uint", 0, "ptr*", &pStore)
        store := ComValue(13, pStore)
        pv := Buffer(32, 0)
        ComCall(5, store, "ptr", Aud.Pkey(), "ptr", pv)
        try {
            if (NumGet(pv, 0, "UShort") = 31)
                return StrGet(NumGet(pv, 8, "ptr"), "UTF-16")
            return ""
        } finally {
            DllCall("ole32\PropVariantClear", "ptr", pv)
        }
    }

    static DefaultId(flow) {
        enum := ComObject(Aud.CLSID_MMDE, Aud.IID_MMDE)
        pDev := 0
        ComCall(4, enum, "int", flow, "int", 1, "ptr*", &pDev)   ; 1 = eMultimedia
        dev := ComValue(13, pDev)
        pId := 0
        ComCall(5, dev, "ptr*", &pId)
        try return StrGet(pId, "UTF-16")
        finally DllCall("ole32\CoTaskMemFree", "ptr", pId)
    }

    static DefaultName(flow) {
        id := Aud.DefaultId(flow)
        for it in Aud.List(flow)
            if (it.id = id)
                return it.name
        return ""
    }

    static SetDefault(id) {
        try {
            Aud.ApplyDefault(Aud.Policy(), id)
        } catch {
            Aud._pol := ""
            Aud.ApplyDefault(Aud.Policy(), id)
        }
    }

    static ApplyDefault(pol, id) {
        loop 3                                                   ; 控制台/多媒体/通信 三个角色都切
            ComCall(13, pol, "wstr", id, "int", A_Index - 1)
    }
}

; ---------------------------------------------------------------------
; 无线网络
; ---------------------------------------------------------------------
Netsh(args) {
    static tmp := A_Temp "\quickbar_netsh.txt"
    try FileDelete(tmp)
    RunWait(A_ComSpec ' /c chcp 65001>nul & netsh ' args ' > "' tmp '" 2>&1', , "Hide")
    return FileExist(tmp) ? FileRead(tmp, "UTF-8") : ""
}

WifiCurrent() {
    txt := Netsh("wlan show interfaces")
    if RegExMatch(txt, "mi)^\s*(?:SSID|无线网络名称)\s*:\s*(.+?)\s*$", &m)
        return m[1]
    return ""
}

WifiProfiles() {
    out := []
    for line in StrSplit(Netsh("wlan show profiles"), "`n", "`r") {
        if RegExMatch(line, "i)^\s*(?:All User Profile|所有用户配置文件)\s*:\s*(.+?)\s*$", &m)
            out.Push(m[1])
    }
    return out
}

SafeArg(s) => RegExReplace(s, '["&|<>^%]')

; ---------------------------------------------------------------------
; 小工具
; ---------------------------------------------------------------------
ShortName(s, n := 10) {
    s := RegExReplace(s, "\s*\([^)]*\)\s*$", "")
    return StrLen(s) > n ? SubStr(s, 1, n) "…" : s
}

Flash(msg) {
    ToolTip(msg)
    SetTimer(() => ToolTip(), -1800)
}

IsOverBar() {
    global bar
    MouseGetPos(, , &w)
    return (w = bar.Hwnd)
}

; ---------------------------------------------------------------------
; 界面
; ---------------------------------------------------------------------
bar := Gui("-Caption +AlwaysOnTop +ToolWindow", "QuickBar")
bar.BackColor := BG
bar.MarginX := 0
bar.MarginY := 0

bar.SetFont("s" sc(12) " c8A8A8A8", FONT_ICON)
ctlGrip   := bar.Add("Text", "x" sc(2) " y" sc(4) " w" sc(14) " h" sc(28) " +0x1 +0x200 +Background" BG, Chr(0xE76F))
bar.SetFont("s" sc(12) " c" FG, FONT_ICON)
ctlMute   := bar.Add("Text", "x" sc(18) " y" sc(4) " w" sc(28) " h" sc(28) " +0x1 +0x200 +Background" BG, Chr(0xE767))
bar.SetFont("s" sc(10) " c" FG, FONT_UI)
ctlVol    := bar.Add("Slider", "x" sc(50) " y" sc(8) " w" sc(96) " Range0-100 ToolTip", 100)
ctlVolTxt := bar.Add("Text", "x" sc(150) " y" sc(4) " w" sc(44) " h" sc(28) " +0x1 +0x200 +Background" BG, "100%")

ctlOut    := bar.Add("Text", "x" sc(198) " y" sc(4) " w" sc(136) " h" sc(28) " +0x1 +0x200 +Background" BG, "输出")
ctlIn     := bar.Add("Text", "x" sc(338) " y" sc(4) " w" sc(136) " h" sc(28) " +0x1 +0x200 +Background" BG, "输入")

bar.SetFont("s" sc(12) " c" FG, FONT_ICON)
ctlWifi   := bar.Add("Text", "x" sc(478) " y" sc(4) " w" sc(28) " h" sc(28) " +0x1 +0x200 +Background" BG, Chr(0xE701))
ctlBt     := bar.Add("Text", "x" sc(510) " y" sc(4) " w" sc(28) " h" sc(28) " +0x1 +0x200 +Background" BG, Chr(0xE702))
ctlNotify := bar.Add("Text", "x" sc(542) " y" sc(4) " w" sc(28) " h" sc(28) " +0x1 +0x200 +Background" BG, Chr(0xEA8F))
ctlMore   := bar.Add("Text", "x" sc(574) " y" sc(4) " w" sc(28) " h" sc(28) " +0x1 +0x200 +Background" BG, Chr(0xE712))

ctlAll := [ctlGrip, ctlMute, ctlOut, ctlIn, ctlWifi, ctlBt, ctlNotify, ctlMore]

; ---- 事件绑定 ----
ctlMute.OnEvent("Click", (*) => ToggleMute())
ctlOut.OnEvent("Click", OnClickOut)
ctlIn.OnEvent("Click", OnClickIn)
ctlWifi.OnEvent("Click", (*) => ShowWifiMenu())
ctlBt.OnEvent("Click", (*) => Run("ms-settings:bluetooth"))
ctlNotify.OnEvent("Click", (*) => Send("#n"))
ctlMore.OnEvent("Click", (*) => Send("#a"))

volGuard := false
ctlVol.OnEvent("Change", OnVolumeChange)

OnVolumeChange(ctrl, *) {
    global volGuard, ctlVolTxt
    if (volGuard)
        return
    try {
        SoundSetVolume(ctrl.Value)
        ctlVolTxt.Text := Round(ctrl.Value) "%"
    }
}

ToggleMute(*) {
    global ctlMute
    try {
        SoundSetMute(-1)
        RefreshLabels()
        Flash(SoundGetMute() ? "已静音" : "已取消静音")
    }
}

; ---- 设备菜单 ----
OnClickOut(*) {
    ShowDeviceMenu(0)
}

OnClickIn(*) {
    ShowDeviceMenu(1)
}

ShowDeviceMenu(flow) {
    mnu := Menu()
    cur := ""
    try cur := Aud.DefaultId(flow)
    items := []
    try items := Aud.List(flow)
    seen := Map()
    for it in items {
        nm := it.name
        if seen.Has(nm) {
            seen[nm] += 1
            nm := nm " (" seen[nm] ")"
        } else
            seen[nm] := 1
        label := (it.id = cur ? "✓ " : "   ") nm
        mnu.Add(label, ((id, name, *) => SwitchDevice(id, name)).Bind(it.id, nm))
    }
    if !items.Length
        mnu.Add("（无可用设备）", (*) => 0)
    mnu.Add()
    mnu.Add("声音设置…", (*) => Run("ms-settings:sound"))
    mnu.Add("音量合成器…", (*) => Run("ms-settings:apps-volume"))
    mnu.Show()
}

SwitchDevice(id, name) {
    try {
        Aud.SetDefault(id)
        Sleep 120
        RefreshLabels()
        Flash("已切换到：" ShortName(name, 16))
    } catch as e {
        Flash("切换失败：" e.Message)
    }
}

; ---- 网络菜单 ----
ShowWifiMenu() {
    mnu := Menu()
    cur := WifiCurrent()
    mnu.Add(cur ? "已连接：" cur : "当前未连接 Wi-Fi", (*) => Run("ms-settings:network-wifi"))
    mnu.Add()
    for p in WifiProfiles() {
        label := (p = cur ? "✓ " : "   ") p
        mnu.Add(label, ((name, *) => ConnectWifi(name)).Bind(p))
    }
    if (cur) {
        mnu.Add()
        mnu.Add("断开当前 Wi-Fi", DisconnectWifi)
    }
    mnu.Add()
    mnu.Add("网络和 Internet 设置…", (*) => Run("ms-settings:network"))
    mnu.Show()
}

ConnectWifi(name, *) {
    Flash("正在连接 " name " …")
    RunWait('netsh.exe wlan connect name="' name '"', , "Hide")
    Sleep 1500
    RefreshLabels()
    cur := WifiCurrent()
    Flash(cur = name ? "已连接到 " name : "连接请求已发送：" (cur ? cur : name))
}

DisconnectWifi(*) {
    RunWait(A_ComSpec ' /c netsh wlan disconnect', , "Hide")
    Sleep 900
    RefreshLabels()
    Flash("已断开 Wi-Fi")
}

; ---- 状态刷新 ----
RefreshLabels() {
    global ctlVol, ctlVolTxt, ctlMute, ctlOut, ctlIn, ctlWifi, volGuard
    try {
        v := Round(SoundGetVolume())
        volGuard := true
        ctlVol.Value := v
        ctlVolTxt.Text := v "%"
        volGuard := false
        ctlMute.Text := Chr(SoundGetMute() ? 0xE74F : 0xE767)
    }
    try ctlOut.Text := "输出 " ShortName(Aud.DefaultName(0))
    try ctlIn.Text  := "输入 " ShortName(Aud.DefaultName(1))
    try ctlWifi.Text := Chr(0xE701)
}

; ---- 悬停反馈 ----
hoverCtrl := 0
SetTimer(UpdateHover, 180)

UpdateHover() {
    global bar, ctlAll, hoverCtrl, BG, BG_HOVER
    MouseGetPos(, , &w, &c)
    target := 0
    if (w = bar.Hwnd && c) {
        for ctl in ctlAll
            if (ctl.Hwnd = c)
                target := ctl
    }
    if (target = hoverCtrl)
        return
    if IsObject(hoverCtrl)
        try hoverCtrl.Opt("Background" BG)
    hoverCtrl := target
    if IsObject(hoverCtrl)
        try hoverCtrl.Opt("Background" BG_HOVER)
    ; Control backgrounds update without redrawing the whole window.
}

; ---- 定时同步（鼠标不在条上时才覆盖滑块）----
SetTimer(TickRefresh, 1000)

TickRefresh() {
    global ctlVol, ctlVolTxt, volGuard
    if IsOverBar()
        return
    try {
        v := Round(SoundGetVolume())
        if (Abs(v - ctlVol.Value) > 1) {
            volGuard := true
            ctlVol.Value := v
            ctlVolTxt.Text := v "%"
            volGuard := false
        }
    }
}

; ---- 拖动与位置记忆 ----
OnMessage(0x0201, WM_LBUTTONDOWN_Bar)   ; WM_LBUTTONDOWN
OnMessage(0x0232, WM_EXITSIZEMOVE_Bar)  ; WM_EXITSIZEMOVE

WM_LBUTTONDOWN_Bar(wParam, lParam, msg, hwnd) {
    global bar, ctlGrip
    if (hwnd = bar.Hwnd || hwnd = ctlGrip.Hwnd) {
        PostMessage(0xA1, 2, 0, , "ahk_id " bar.Hwnd)   ; WM_NCLBUTTONDOWN / HTCAPTION
        return 0
    }
}

WM_EXITSIZEMOVE_Bar(wParam, lParam, msg, hwnd) {
    global bar, INI_PATH
    if (hwnd = bar.Hwnd) {
        SaveDisplayPosition()
    }
}

; ---- 滚轮调音量 ----
OnMessage(0x020A, WM_MOUSEWHEEL_Bar)    ; WM_MOUSEWHEEL

WM_MOUSEWHEEL_Bar(wParam, lParam, msg, hwnd) {
    global bar, ctlVol, ctlVolTxt
    if !IsOverBar()
        return
    delta := (wParam >> 16) & 0xFFFF
    if (delta > 0x8000)
        delta -= 0x10000
    step := delta > 0 ? 2 : -2
    v := ctlVol.Value + step
    v := v < 0 ? 0 : (v > 100 ? 100 : v)
    try SoundSetVolume(v)
    ctlVol.Value := v
    ctlVolTxt.Text := Round(v) "%"
    return 0
}

; ---- 托盘菜单 ----
A_TrayMenu.Delete()
A_TrayMenu.Add("显示/隐藏 (Win+\)", (*) => ToggleBar())
A_TrayMenu.Add()
A_TrayMenu.Add("选择显示屏…", (*) => BuildDisplayMenu())
A_TrayMenu.Add("恢复默认位置", ResetPosition)
A_TrayMenu.Add("开机自动启动", ToggleAutostart)
A_TrayMenu.Add()
A_TrayMenu.Add("重新加载脚本", (*) => Reload())
A_TrayMenu.Add("退出", (*) => ExitApp())

RUN_KEY := "HKCU\Software\Microsoft\Windows\CurrentVersion\Run"
if RegRead(RUN_KEY, "QuickBar", "")
    A_TrayMenu.Check("开机自动启动")

ToggleAutostart(*) {
    global RUN_KEY
    if RegRead(RUN_KEY, "QuickBar", "") {
        RegDelete(RUN_KEY, "QuickBar")
        A_TrayMenu.Uncheck("开机自动启动")
        Flash("已取消开机自启")
    } else {
        RegWrite('"' A_AhkPath '" "' A_ScriptFullPath '"', "REG_SZ", RUN_KEY, "QuickBar")
        A_TrayMenu.Check("开机自动启动")
        Flash("已设为开机自启")
    }
}

ToggleBar(*) {
    global bar
    global manuallyHidden, barVisible, lastArea
    manuallyHidden := !manuallyHidden
    if manuallyHidden {
        bar.Hide()
        barVisible := false
    } else {
        lastArea := ""
        PlaceOnDisplay()
    }
}

#\::ToggleBar()


; Identify the built-in display by its monitor hardware ID. WMI reports
; embedded display technologies independently of Windows display numbers.
InternalModels() {
    models := Map()
    try {
        services := ComObjGet("winmgmts:\\.\root\wmi")
        for item in services.ExecQuery("SELECT InstanceName, VideoOutputTechnology FROM WmiMonitorConnectionParams") {
            tech := Integer(item.VideoOutputTechnology)
            if (tech = 6 || tech = 11 || tech = 13 || tech = 2147483648 || tech = -2147483648) {
                if RegExMatch(item.InstanceName, "i)^DISPLAY\\([^\\]+)", &match)
                    models[StrUpper(match[1])] := true
            }
        }
    }
    return models
}

; Display selection uses the monitor interface ID so Windows display numbers
; may change without losing the user's selection.
EnumerateDisplays() {
    displays := []
    models := InternalModels()
    Loop MonitorGetCount() {
        index := A_Index
        name := MonitorGetName(index)
        MonitorGetWorkArea(index, &left, &top, &right, &bottom)
        device := Buffer(840, 0)
        NumPut("UInt", 840, device)
        id := name
        if DllCall("EnumDisplayDevicesW", "Str", name, "UInt", 0, "Ptr", device, "UInt", 1) {
            candidate := StrGet(device.Ptr + 328, 128, "UTF-16")
            if candidate != ""
                id := candidate
        }
        isInternal := RegExMatch(id, "i)DISPLAY#([^#]+)#", &match) && models.Has(StrUpper(match[1]))
        displays.Push({id: id, name: name, primary: index = MonitorGetPrimary(),
            internal: isInternal, left: left, top: top, right: right, bottom: bottom})
    }
    return displays
}

SelectedDisplay() {
    global INI_PATH
    selection := IniRead(INI_PATH, "display", "target", "auto")
    displays := EnumerateDisplays()
    primary := false
    for display in displays {
        if display.primary
            primary := display
        if (selection = "auto" && display.internal) || (selection != "auto" && selection = display.id)
            return display
    }
    if selection = "auto" || selection = "primary"
        return primary
    ; Hide while an explicitly selected display is disconnected.
    return false
}

ChooseDisplay(id, *) {
    global INI_PATH, lastArea, manuallyHidden
    IniWrite(id, INI_PATH, "display", "target")
    manuallyHidden := false
    lastArea := ""
    PlaceOnDisplay()
}

BuildDisplayMenu() {
    global INI_PATH
    selected := IniRead(INI_PATH, "display", "target", "auto")
    displayMenu := Menu()
    displayMenu.Add("自动（优先内屏）", (*) => ChooseDisplay("auto"))
    displayMenu.Add("主屏幕", (*) => ChooseDisplay("primary"))
    if selected = "auto"
        displayMenu.Check("自动（优先内屏）")
    else if selected = "primary"
        displayMenu.Check("主屏幕")
    for display in EnumerateDisplays() {
        label := display.name (display.primary ? " · 主屏" : "") (display.internal ? " · 内屏" : "")
        displayMenu.Add(label, ChooseDisplay.Bind(display.id))
        if selected = display.id
            displayMenu.Check(label)
    }
    displayMenu.Show()
}

ResetPosition(*) {
    global INI_PATH, lastArea, manuallyHidden
    IniWrite("", INI_PATH, "position", "dx")
    IniWrite("", INI_PATH, "position", "dy")
    manuallyHidden := false
    lastArea := ""
    PlaceOnDisplay()
}

PlaceOnDisplay(*) {
    global bar, BAR_W, BAR_H, INI_PATH, barVisible, lastArea, manuallyHidden
    if manuallyHidden
        return
    area := false
    try area := SelectedDisplay()
    if !IsObject(area) {
        if barVisible
            bar.Hide()
        barVisible := false
        lastArea := ""
        return
    }
    signature := area.id ":" area.left ":" area.top ":" area.right ":" area.bottom
    if barVisible && signature = lastArea
        return
    width := Min(BAR_W, area.right - area.left)
    height := Min(BAR_H, area.bottom - area.top)
    dx := IniRead(INI_PATH, "position", "dx", "")
    dy := IniRead(INI_PATH, "position", "dy", "")
    if dx = "" || dy = "" {
        dx := (area.right - area.left - width) // 2
        dy := 8
    }
    x := area.left + Max(0, Min(Integer(dx), area.right - area.left - width))
    y := area.top + Max(0, Min(Integer(dy), area.bottom - area.top - height))
    bar.Show("x" x " y" y " w" width " h" height " NoActivate")
    barVisible := true
    lastArea := signature
    RefreshLabels()
}

SaveDisplayPosition() {
    global bar, INI_PATH
    area := SelectedDisplay()
    if !IsObject(area)
        return
    bar.GetPos(&x, &y, &w, &h)
    x := Max(area.left, Min(x, area.right - w))
    y := Max(area.top, Min(y, area.bottom - h))
    bar.Move(x, y)
    IniWrite(x - area.left, INI_PATH, "position", "dx")
    IniWrite(y - area.top, INI_PATH, "position", "dy")
}

WM_DISPLAYCHANGE_Bar(*) {
    SetTimer(PlaceOnDisplay, -1200)
}

manuallyHidden := false
barVisible := false
lastArea := ""
OnMessage(0x007E, WM_DISPLAYCHANGE_Bar)
PlaceOnDisplay()
SetTimer(PlaceOnDisplay, 15000)
if A_Args.Length && A_Args[1] = "--smoke-test"
    SetTimer(VerifyStartup, -4000)

VerifyStartup() {
    global bar, barVisible
    ExitApp(barVisible && DllCall("IsWindowVisible", "ptr", bar.Hwnd) && IsObject(SelectedDisplay()) ? 0 : 1)
}

; Recover the bar even if the selected display is disconnected.
#+\::ChooseDisplay("auto")
