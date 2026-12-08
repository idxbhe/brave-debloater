## Brave DeBloater - a small Win32 GUI to toggle Brave browser feature /
## bloatware policies through the Windows registry, plus Secure DNS settings.

import std/options
import std/strutils
import winim/lean
import winim/inc/[commctrl, shellapi]
import registry, policy, dns

# ---------------------------------------------------------------------------
# Control IDs
# ---------------------------------------------------------------------------

const
  ID_LIST          = 1000
  ID_BTN_REFRESH   = 1001
  ID_BTN_CHECKALL  = 1002
  ID_BTN_CLEARALL  = 1003
  ID_BTN_REVERTALL = 1004
  ID_BTN_APPLY     = 1005
  ID_BTN_REVERT    = 1006

  ID_DNS_MODE      = 1010
  ID_DNS_PROVIDER  = 1011
  ID_DNS_TEMPLATE  = 1012
  ID_DNS_APPLY     = 1013
  ID_DNS_REVERT    = 1014

  ID_STATUS   = 1020
  ID_DNS_HINT = 1021

  IDC_STATIC = -1

  # Controls of the modal confirmation pop-up (see confirm()).
  IDC_CONFIRM_YES = 2001
  IDC_CONFIRM_NO  = 2002

  # Layout: derive everything from one margin so left/right padding match.
  Margin   = 12
  ClientW  = 900
  ClientH  = 520
  InnerW   = ClientW - 2 * Margin   # 876

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------

var
  gInstance: HINSTANCE
  gHwnd: HWND
  gStore: PolicyStore
  ghList: HWND
  ghStatus: HWND
  ghMode: HWND
  ghProvider: HWND
  ghTemplate: HWND
  ghHint: HWND
  ghFont: HFONT
  gHeaderFont: HFONT
  gLoaded = false
  # Group model: maps each policy row to its group, plus the group titles in
  # display order. Group headers carry a master checkbox (see drawGroupHeader).
  gGroupOfItem: seq[int]
  gGroupNames: seq[string]
  gGroupCount = 0
  # Unsaved-changes tracking: set on any user edit, cleared by refreshAll.
  gDirty = false
  gSuppressDirty = false
  # Set by WM_LBUTTONDBLCLK so the second WM_LBUTTONUP does not toggle twice.
  gSkipNextUp = false
  # Modal confirmation pop-up state (see confirm()).
  gConfirmFont: HFONT
  gConfirmNoBtn: HWND
  gConfirmResult = false
  gConfirmDone = false
  gConfirmClassReady = false

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

proc setFont(h: HWND) =
  if ghFont != 0 and h != 0:
    discard SendMessageW(h, WM_SETFONT, cast[WPARAM](ghFont), 1)

proc createControl(class: string, text: string, style: DWORD,
    x, y, w, h: int, id: int, parent: HWND): HWND =
  result = CreateWindowExW(0, class, text, WS_CHILD or WS_VISIBLE or style,
    int32(x), int32(y), int32(w), int32(h), parent, cast[HMENU](id), gInstance, nil)

proc setText(h: HWND, text: string) =
  if h != 0:
    discard SetWindowTextW(h, text)

proc getText(h: HWND): string =
  if h == 0:
    return ""
  let n = GetWindowTextLengthW(h)
  if n <= 0:
    return ""
  var buf = newWString(n + 1)
  let got = GetWindowTextW(h, buf, n + 2)
  if got <= 0:
    return ""
  result = $buf

proc comboReset(h: HWND) =
  if h != 0:
    discard SendMessageW(h, CB_RESETCONTENT, 0, 0)

proc comboAdd(h: HWND, s: string) =
  if h != 0:
    var w = +$s
    discard SendMessageW(h, CB_ADDSTRING, 0, cast[LPARAM](&w))

proc comboSetSel(h: HWND, idx: int) =
  if h != 0:
    discard SendMessageW(h, CB_SETCURSEL, cast[WPARAM](idx), 0)

proc comboCurSel(h: HWND): int =
  if h == 0:
    return -1
  result = int SendMessageW(h, CB_GETCURSEL, 0, 0)

proc messageInfo(text: string, caption = "Brave DeBloater") =
  discard MessageBoxW(gHwnd, text, caption, MB_OK or MB_ICONINFORMATION)

proc messageError(text: string, caption = "Brave DeBloater") =
  discard MessageBoxW(gHwnd, text, caption, MB_OK or MB_ICONERROR)

# ---------------------------------------------------------------------------
# Modal yes/no confirmation pop-up
#
# MessageBoxW is not used because an MB_YESNO box has a dead close (X) button
# and its buttons cannot be centred. This pop-up is owned by the main window,
# centred on it, answers "No" for both X and Esc, and runs its own message
# loop with the main window disabled so it stays modal.
# ---------------------------------------------------------------------------

proc closeConfirm(hwnd: HWND, answer: bool) =
  gConfirmResult = answer
  gConfirmDone = true
  if gHwnd != 0:
    EnableWindow(gHwnd, TRUE)
    SetActiveWindow(gHwnd)
  if IsWindow(hwnd) != 0:
    DestroyWindow(hwnd)
  if gHwnd != 0 and IsWindow(gHwnd) != 0:
    discard SetForegroundWindow(gHwnd)

proc confirmWndProc(hwnd: HWND, msg: UINT, wParam: WPARAM,
    lParam: LPARAM): LRESULT {.stdcall.} =
  case msg
  of WM_COMMAND:
    case int(wParam) and 0xFFFF
    of IDC_CONFIRM_YES:
      closeConfirm(hwnd, true)
      return 0
    of IDC_CONFIRM_NO, IDCANCEL:
      closeConfirm(hwnd, false)
      return 0
    else: discard
  of WM_CLOSE:
    # The title-bar X answers No, exactly like Esc.
    closeConfirm(hwnd, false)
    return 0
  of WM_KEYDOWN:
    if wParam == VK_ESCAPE:
      closeConfirm(hwnd, false)
      return 0
  of WM_ERASEBKGND:
    var rc: RECT
    discard GetClientRect(hwnd, addr rc)
    discard FillRect(cast[HDC](wParam), addr rc,
      GetSysColorBrush(COLOR_BTNFACE))
    return 1
  of WM_CTLCOLORSTATIC:
    let dc = cast[HDC](wParam)
    discard SetBkMode(dc, TRANSPARENT)
    discard SetTextColor(dc, GetSysColor(COLOR_BTNTEXT))
    return cast[LRESULT](GetSysColorBrush(COLOR_BTNFACE))
  else:
    return DefWindowProcW(hwnd, msg, wParam, lParam)
  return 0

proc confirmFont(): HFONT =
  ## Message-style font shared by the pop-up controls.
  if gConfirmFont == 0:
    gConfirmFont = CreateFontW(-12, 0, 0, 0, FW_NORMAL, 0, 0, 0,
      DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
      CLEARTYPE_QUALITY, DEFAULT_PITCH or FF_SWISS, "Segoe UI")
    if gConfirmFont == 0:
      gConfirmFont = cast[HFONT](GetStockObject(DEFAULT_GUI_FONT))
  result = gConfirmFont

proc ensureConfirmClass() =
  if gConfirmClassReady:
    return
  var wc: WNDCLASSEXW
  wc.cbSize = int32(sizeof(WNDCLASSEXW))
  wc.lpfnWndProc = confirmWndProc
  wc.hInstance = gInstance
  wc.hCursor = LoadCursorW(0, IDC_ARROW)
  wc.hbrBackground = cast[HBRUSH](0)
  wc.lpszClassName = "BraveDeBloaterConfirm"
  if RegisterClassExW(addr wc) != 0:
    gConfirmClassReady = true

proc measureTextHeight(hdc: HDC, s: string, width: int32): int32 =
  var rc = RECT(left: 0, top: 0, right: width, bottom: 0)
  let w = +$s
  discard DrawTextW(hdc, &w, -1, addr rc,
    DT_CALCRECT or DT_WORDBREAK or DT_CENTER)
  result = rc.bottom - rc.top

proc confirm(text: string, caption = "Brave DeBloater"): bool =
  ensureConfirmClass()
  if not gConfirmClassReady or gHwnd == 0:
    result = MessageBoxW(gHwnd, text, caption,
      MB_YESNO or MB_ICONQUESTION) == IDYES
    return

  const
    Pad = 18          # inner padding, also the gap above the buttons
    BtnW = 92         # Yes/No button width
    BtnH = 28
    BtnGap = 12
    BoxW = 400        # client width of the pop-up

  # Wrap the text like a label would, then size the window around it.
  let body = text.replace("\r\n", "\n").replace("\n", "\r\n")
  let font = confirmFont()
  let screen = GetDC(0)
  let oldFont = SelectObject(screen, font)
  let textH = max(20i32, measureTextHeight(screen, body, int32(BoxW - 2 * Pad)))
  discard SelectObject(screen, oldFont)
  discard ReleaseDC(0, screen)

  let clientW = int32(BoxW)
  let clientH = int32(Pad) + textH + int32(Pad) + BtnH + int32(Pad)

  let style = DWORD(WS_POPUP or WS_CAPTION or WS_SYSMENU)
  let exStyle = DWORD(WS_EX_DLGMODALFRAME)
  var wr = RECT(left: 0, top: 0, right: clientW, bottom: clientH)
  discard AdjustWindowRectEx(addr wr, style, 0, exStyle)
  let winW = wr.right - wr.left
  let winH = wr.bottom - wr.top

  # Centre on the main window.
  var pr: RECT
  discard GetWindowRect(gHwnd, addr pr)
  let x = pr.left + (pr.right - pr.left - winW) div 2
  let y = pr.top + (pr.bottom - pr.top - winH) div 2

  var wcap = +$caption
  let h = CreateWindowExW(exStyle, "BraveDeBloaterConfirm", &wcap, style,
    x, y, winW, winH, gHwnd, 0, gInstance, nil)
  if h == 0:
    return false

  var wbody = +$body
  let label = CreateWindowExW(0, "STATIC", &wbody,
    WS_CHILD or WS_VISIBLE or SS_CENTER,
    int32(Pad), int32(Pad), int32(BoxW) - 2 * int32(Pad), textH,
    h, cast[HMENU](IDC_STATIC), gInstance, nil)
  discard SendMessageW(label, WM_SETFONT, cast[WPARAM](font), 1)

  # Buttons are centred horizontally as a group.
  let btnY = int32(Pad) + textH + int32(Pad)
  let groupW = 2 * BtnW + int32(BtnGap)
  let btnX = (clientW - groupW) div 2
  let yes = CreateWindowExW(0, "BUTTON", "Yes",
    WS_CHILD or WS_VISIBLE or WS_TABSTOP or BS_PUSHBUTTON,
    btnX, btnY, BtnW, BtnH, h, cast[HMENU](IDC_CONFIRM_YES), gInstance, nil)
  gConfirmNoBtn = CreateWindowExW(0, "BUTTON", "No",
    WS_CHILD or WS_VISIBLE or WS_TABSTOP or BS_DEFPUSHBUTTON,
    btnX + BtnW + int32(BtnGap), btnY, BtnW, BtnH,
    h, cast[HMENU](IDC_CONFIRM_NO), gInstance, nil)
  for b in [yes, gConfirmNoBtn]:
    discard SendMessageW(b, WM_SETFONT, cast[WPARAM](font), 1)

  gConfirmResult = false
  gConfirmDone = false
  EnableWindow(gHwnd, FALSE)
  discard ShowWindow(h, SW_SHOW)
  discard UpdateWindow(h)
  discard SetActiveWindow(h)
  if gConfirmNoBtn != 0:
    discard SetFocus(gConfirmNoBtn)

  var msg: MSG
  while not gConfirmDone:
    let r = GetMessageW(addr msg, 0, 0, 0)
    if r <= 0:
      if r == 0:
        PostQuitMessage(int32(msg.wParam))
      break
    if IsDialogMessageW(h, addr msg) == 0:
      discard TranslateMessage(addr msg)
      discard DispatchMessageW(addr msg)

  if IsWindow(h) != 0:
    DestroyWindow(h)
  result = gConfirmResult

proc markDirty() =
  ## Flag that the UI holds changes the registry does not have yet.
  if not gSuppressDirty:
    gDirty = true

when defined(bdDebug):
  proc dbg(s: string) =
    var f: File
    if open(f, "K:\\Projects\\brave-debloater\\_dbg.txt", fmAppend):
      f.writeLine s
      f.close()
else:
  template dbg(s: string) = discard

# ---------------------------------------------------------------------------
# ListView setup
# ---------------------------------------------------------------------------

proc addColumn(lv: HWND, index: int, title: string, width: int) =
  var col: LVCOLUMNW
  col.mask = LVCF_FMT or LVCF_WIDTH or LVCF_TEXT
  col.fmt = int32(LVCFMT_LEFT)
  col.cx = int32(width)
  col.pszText = title
  discard ListView_InsertColumn(lv, int32(index), addr col)

proc addGroup(lv: HWND, index: int, header: string) =
  var grp: LVGROUP
  grp.cbSize = int32(sizeof(LVGROUP))
  grp.mask = LVGF_HEADER or LVGF_GROUPID
  # `string` -> LPWSTR converters take the address of a temporary, so keep the
  # wide buffer alive on the stack until the message has been sent.
  var w = +$header
  grp.pszHeader = &w
  grp.iGroupId = int32(index)
  discard ListView_InsertGroup(lv, int32(index), addr grp)

proc addItem(lv: HWND, index: int, text: string, groupId: int): int32 =
  var w = +$text
  var item: LVITEMW
  item.mask = LVIF_TEXT or LVIF_GROUPID
  item.iItem = int32(index)
  item.iSubItem = 0
  item.pszText = &w
  item.iGroupId = int32(groupId)
  result = ListView_InsertItem(lv, addr item)

proc setSubItem(lv: HWND, index: int, sub: int, text: string) =
  ListView_SetItemText(lv, int32(index), int32(sub), text)

proc setCheck(lv: HWND, index: int, checked: bool) =
  var lvi = LVITEMW(stateMask: LVIS_STATEIMAGEMASK,
    state: UINT(INDEXTOSTATEIMAGEMASK(if checked: 2 else: 1)))
  discard SendMessageW(lv, LVM_SETITEMSTATE, cast[WPARAM](index), cast[LPARAM](addr lvi))

proc isChecked(lv: HWND, index: int): bool =
  let st = int(SendMessageW(lv, LVM_GETITEMSTATE, cast[WPARAM](index),
    cast[LPARAM](LVIS_STATEIMAGEMASK)))
  result = ((st shr 12) - 1) != 0

proc fillTooltip(pszText: LPWSTR, cchTextMax: int32, s: string) =
  ## Copy `s` into a LVN_GETINFOTIP wide-char buffer, NUL terminated.
  if pszText == nil or cchTextMax <= 0:
    return
  var w = +$s
  let n = min(w.len, cchTextMax - 1)
  if n > 0:
    copyMem(cast[ptr byte](pszText), cast[ptr byte](&w), n * 2)
  let dest = cast[ptr UncheckedArray[WCHAR]](pszText)
  dest[n] = WCHAR(0)

# ---------------------------------------------------------------------------
# Group master checkboxes (owner-drawn group headers)
# ---------------------------------------------------------------------------

proc groupStats(groupId: int): tuple[checked, total: int] =
  for i, g in gGroupOfItem:
    if g == groupId:
      inc result.total
      if isChecked(ghList, i):
        inc result.checked

proc groupAllChecked(groupId: int): bool =
  let s = groupStats(groupId)
  result = s.total > 0 and s.checked == s.total

proc setGroupChecked(groupId: int, checked: bool) =
  var changed = false
  for i, g in gGroupOfItem:
    if g == groupId and isChecked(ghList, i) != checked:
      setCheck(ghList, i, checked)
      changed = true
  if changed:
    markDirty()
  InvalidateRect(ghList, nil, TRUE)

proc groupIdFromRect(rc: RECT): int =
  ## Resolve which group header is being painted from the rectangle the
  ## ListView reports for it (group-header passes carry dwItemSpec = 0).
  result = -1
  for gid in 0 ..< gGroupCount:
    var hr: RECT
    if ListView_GetGroupRect(ghList, int32(gid), LVGGR_HEADER, addr hr) != 0:
      if hr.left == rc.left and hr.top == rc.top and hr.bottom == rc.bottom:
        return gid
  # Fallback for small offsets: match on the vertical band instead.
  for gid in 0 ..< gGroupCount:
    var hr: RECT
    if ListView_GetGroupRect(ghList, int32(gid), LVGGR_HEADER, addr hr) != 0:
      if rc.top >= hr.top - 2 and rc.top < hr.bottom:
        return gid

proc paintGroupHeader(dc: LPNMLVCUSTOMDRAW, groupId: int) =
  ## Paint the checkbox + title of one group header.
  if groupId < 0 or groupId >= gGroupCount or groupId >= gGroupNames.len:
    return
  var rc: RECT
  if ListView_GetGroupRect(ghList, int32(groupId), LVGGR_HEADER, addr rc) == 0:
    return
  let hdc = dc.nmcd.hdc
  var bg = rc
  discard FillRect(hdc, addr bg, GetSysColorBrush(COLOR_BTNFACE))
  discard SetBkMode(hdc, TRANSPARENT)
  discard SetTextColor(hdc, GetSysColor(COLOR_WINDOWTEXT))

  # A 1px separator under the header band makes it read as a group header.
  var sep = rc
  sep.top = rc.bottom - 1
  discard FillRect(hdc, addr sep, GetSysColorBrush(COLOR_BTNSHADOW))

  # 14px checkbox, vertically centred in the header.
  const Box = 14
  let boxTop = rc.top + max(0, (rc.bottom - rc.top - Box) div 2)
  var box = RECT(left: rc.left + 4, top: boxTop, right: rc.left + 4 + Box,
    bottom: boxTop + Box)
  var flags: UINT = DFCS_BUTTONCHECK
  if groupAllChecked(groupId):
    flags = flags or DFCS_CHECKED
  discard DrawFrameControl(hdc, addr box, DFC_BUTTON, flags)

  let old = SelectObject(hdc, gHeaderFont)
  var textRc = rc
  textRc.left = box.right + 6
  textRc.right = rc.right - 6
  textRc.bottom = rc.bottom - 1   # keep text off the separator line
  discard DrawTextW(hdc, +$gGroupNames[groupId], -1, addr textRc,
    DT_LEFT or DT_VCENTER or DT_SINGLELINE or DT_END_ELLIPSIS)
  discard SetBkMode(hdc, OPAQUE)
  discard SelectObject(hdc, old)

proc drawGroupHeader(dc: LPNMLVCUSTOMDRAW): LRESULT =
  ## Paint group headers instead of the default look.
  let rc = dc.nmcd.rc
  let groupId = groupIdFromRect(rc)
  if groupId >= 0:
    paintGroupHeader(dc, groupId)
    result = CDRF_SKIPDEFAULT
    return
  # The reported rectangle did not identify a single header (it can be the
  # whole group band), so repaint every header it touches.
  var painted = 0
  for gid in 0 ..< gGroupCount:
    var hr: RECT
    if ListView_GetGroupRect(ghList, int32(gid), LVGGR_HEADER, addr hr) != 0:
      if hr.bottom > rc.top and hr.top < rc.bottom:
        paintGroupHeader(dc, gid)
        inc painted
  dbg("hdr fallback painted=" & $painted)
  result = CDRF_DODEFAULT

proc clearSelection() =
  ## Drop any row highlight/focus so a header click never looks like a row
  ## click. Runs on the next event-loop turn so it also beats whatever the
  ## ListView decides on the button that started the click.
  ListView_SetItemState(ghList, -1, 0,
    UINT(LVIS_SELECTED or LVIS_FOCUSED))

proc handleListClick(pt: POINT): bool =
  ## Toggle a whole group when its header (checkbox or title) is clicked.
  result = false
  for gid in 0 ..< gGroupCount:
    var rc: RECT
    if ListView_GetGroupRect(ghList, int32(gid), LVGGR_HEADER, addr rc) != 0:
      if pt.x >= rc.left and pt.x < rc.right and
          pt.y >= rc.top and pt.y < rc.bottom:
        dbg("  HIT " & $gid)
        setGroupChecked(gid, not groupAllChecked(gid))
        clearSelection()
        return true

proc listSubclass(hWnd: HWND, msg: UINT, wParam: WPARAM, lParam: LPARAM,
    uIdSubclass: UINT_PTR, dwRefData: DWORD_PTR): LRESULT {.stdcall.} =
  ## Catch clicks on the list so group headers can act as master checkboxes.
  dbg("msg " & $msg)
  # The button that STARTS the click is what makes the ListView select a row
  # underneath the header. Intercept there and swallow it for header hits.
  if msg == WM_LBUTTONDOWN or msg == WM_LBUTTONDBLCLK:
    if msg == WM_LBUTTONDBLCLK:
      # A double click toggles only once: swallow it entirely.
      gSkipNextUp = true
      return 0
    var pt = POINT(x: int32(GET_X_LPARAM(lParam)),
      y: int32(GET_Y_LPARAM(lParam)))
    if handleListClick(pt):
      gSkipNextUp = true
      # Swallow so the ListView does not select/highlight a child row.
      return 0
    gSkipNextUp = false
  elif msg == WM_LBUTTONUP:
    if gSkipNextUp:
      gSkipNextUp = false
      return 0
  result = DefSubclassProc(hWnd, msg, wParam, lParam)

# ---------------------------------------------------------------------------
# Data loading / refresh
# ---------------------------------------------------------------------------

proc updateStatusLabel() =
  var active = 0
  for def in Policies:
    if gStore.isApplied(def):
      inc active
  var txt = "Writes: " & gStore.rootShortName() & "   |   Reads: HKLM + HKCU"
  if gStore.root == rkHklm:
    txt &= "   |   Administrator (machine-wide)"
  else:
    txt &= "   |   Run as admin to write HKLM"
  txt &= "   |   " & $active & "/" & $(Policies.len) & " active"
  setText(ghStatus, txt)

proc populateList() =
  ListView_DeleteAllItems(ghList)
  # Deleting items does not delete their groups, so clear those too, otherwise
  # every refresh would stack another set of headers.
  ListView_RemoveAllGroups(ghList)
  gGroupOfItem.setLen 0
  gGroupNames.setLen 0
  gGroupCount = 0
  var lastGroup = ""
  var index = 0
  for def in Policies:
    if def.group != lastGroup:
      addGroup(ghList, gGroupCount, def.group)
      gGroupNames.add def.group
      lastGroup = def.group
      inc gGroupCount
    discard addItem(ghList, index, def.label, gGroupCount - 1)
    gGroupOfItem.add(gGroupCount - 1)
    setSubItem(ghList, index, 1, def.group)
    setSubItem(ghList, index, 2, def.valueName)
    setSubItem(ghList, index, 3, statusOf(gStore, def))
    setCheck(ghList, index, gStore.isApplied(def))
    inc index

proc loadDnsControls() =
  let st = gStore.readDnsState()
  comboReset(ghMode)
  comboAdd(ghMode, "Off")
  comboAdd(ghMode, "Automatic (use current service)")
  comboAdd(ghMode, "Secure (DNS-over-HTTPS)")
  case st.mode
  of "off": comboSetSel(ghMode, 0)
  of "secure": comboSetSel(ghMode, 2)
  else: comboSetSel(ghMode, 1)

  comboReset(ghProvider)
  var idx = 0
  var matched = 0
  for p in Providers:
    comboAdd(ghProvider, p.name)
    if p.templateUrl.len > 0 and p.templateUrl == st.templateUrl:
      matched = idx
    inc idx
  comboSetSel(ghProvider, if st.hasTemplate and matched > 0: matched else: 0)

  if st.hasTemplate:
    setText(ghTemplate, st.templateUrl)
  else:
    setText(ghTemplate, Providers[0].templateUrl)

  let cur = comboCurSel(ghProvider)
  if cur >= 0 and cur < Providers.len:
    setText(ghHint, Providers[cur].note)

proc refreshAll() =
  ## Rebuild the UI from the registry; counts as a clean, saved state.
  gSuppressDirty = true
  populateList()
  loadDnsControls()
  updateStatusLabel()
  gSuppressDirty = false
  gDirty = false
  InvalidateRect(ghList, nil, TRUE)

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

proc applyChecked() =
  var applied = 0
  var failed = 0
  for i, def in Policies:
    if isChecked(ghList, i):
      if gStore.apply(def): inc applied else: inc failed
  refreshAll()
  if failed > 0:
    messageError("Applied " & $applied & " policies, but " & $failed &
      " failed. Try running as administrator.")
  else:
    messageInfo("Applied " & $applied & " policies.")

proc revertChecked() =
  var reverted = 0
  var failed = 0
  for i, def in Policies:
    if isChecked(ghList, i):
      if gStore.revert(def): inc reverted else: inc failed
  refreshAll()
  if failed > 0:
    messageError("Reverted " & $reverted & " policies, but " & $failed & " failed.")
  else:
    messageInfo("Reverted " & $reverted & " policies.")

proc revertAll() =
  if not confirm("Remove ALL Brave policies managed by this tool?"):
    return
  var reverted = 0
  for def in Policies:
    if gStore.revert(def): inc reverted
  discard gStore.revertDns()
  refreshAll()
  messageInfo("Reverted " & $reverted & " policies and cleared Secure DNS settings.")

proc checkAll() =
  var changed = false
  for i in 0 ..< Policies.len:
    if not isChecked(ghList, i):
      setCheck(ghList, i, true)
      changed = true
  if changed:
    markDirty()
  InvalidateRect(ghList, nil, TRUE)

proc clearAll() =
  var changed = false
  for i in 0 ..< Policies.len:
    if isChecked(ghList, i):
      setCheck(ghList, i, false)
      changed = true
  if changed:
    markDirty()
  InvalidateRect(ghList, nil, TRUE)

proc applyDns() =
  let modeIdx = comboCurSel(ghMode)
  let mode = case modeIdx
    of 0: "off"
    of 2: "secure"
    else: "automatic"
  var tpl = ""
  if mode == "secure":
    tpl = getText(ghTemplate).strip()
    if tpl.len == 0:
      messageError("Secure DNS needs a template URL. Pick a provider or enter one.")
      return
  if gStore.applyDns(mode, tpl):
    loadDnsControls()
    updateStatusLabel()
    messageInfo("Secure DNS settings applied.")
  else:
    messageError("Could not write DNS policies. Try running as administrator.")

proc revertDns() =
  if gStore.revertDns():
    loadDnsControls()
    messageInfo("Secure DNS settings reverted.")
  else:
    messageError("Could not revert DNS policies.")

# ---------------------------------------------------------------------------
# Window procedure
# ---------------------------------------------------------------------------

proc WndProc(hwnd: HWND, msg: UINT, wParam: WPARAM, lParam: LPARAM): LRESULT {.stdcall.} =
  case msg
  of WM_COMMAND:
    let id = int(uint16(wParam and 0xFFFF))
    let code = int(uint16((wParam shr 16) and 0xFFFF))
    case id
    of ID_BTN_APPLY: applyChecked()
    of ID_BTN_REVERT: revertChecked()
    of ID_BTN_REVERTALL: revertAll()
    of ID_BTN_REFRESH: refreshAll()
    of ID_BTN_CHECKALL: checkAll()
    of ID_BTN_CLEARALL: clearAll()
    of ID_DNS_APPLY: applyDns()
    of ID_DNS_REVERT: revertDns()
    of ID_DNS_MODE:
      if code == CBN_SELCHANGE:
        markDirty()
    of ID_DNS_TEMPLATE:
      if code == EN_CHANGE:
        markDirty()
    of ID_DNS_PROVIDER:
      if code == CBN_SELCHANGE:
        let idx = comboCurSel(ghProvider)
        if idx >= 0 and idx < Providers.len:
          if Providers[idx].templateUrl.len > 0:
            setText(ghTemplate, Providers[idx].templateUrl)
          setText(ghHint, Providers[idx].note)
        markDirty()
    else: discard
    return 0

  of WM_NOTIFY:
    let nm = cast[LPNMHDR](lParam)
    if nm != nil and nm.idFrom == ID_LIST:
      let code = int32(nm.code)
      if code == LVN_GETINFOTIPW:
        let tip = cast[LPNMLVGETINFOTIPW](nm)
        let i = tip.iItem
        if i >= 0 and i < Policies.len:
          fillTooltip(tip.pszText, tip.cchTextMax, Policies[i].description)
      elif code == LVN_ITEMCHANGED:
        # A check-state flip by the user marks the UI dirty.
        if not gSuppressDirty:
          let nv = cast[LPNMLISTVIEW](lParam)
          if nv != nil and nv.iItem >= 0 and
              (nv.uChanged and UINT(LVIF_STATE)) != 0 and
              (nv.uNewState and UINT(LVIS_STATEIMAGEMASK)) !=
                (nv.uOldState and UINT(LVIS_STATEIMAGEMASK)):
            gDirty = true
            # Keep the group's master checkbox in sync with its rows.
            InvalidateRect(ghList, nil, FALSE)
      elif code == NM_CUSTOMDRAW:
        let dc = cast[LPNMLVCUSTOMDRAW](lParam)
        if dc != nil:
          dbg("cd stage=" & $dc.nmcd.dwDrawStage & " type=" & $dc.dwItemType &
            " spec=" & $dc.nmcd.dwItemSpec & " rc=" & $dc.nmcd.rc.left & "," &
            $dc.nmcd.rc.top & "," & $dc.nmcd.rc.right & "," & $dc.nmcd.rc.bottom)
          let stage = int32(dc.nmcd.dwDrawStage)
          if stage == CDDS_PREPAINT:
            # Group headers arrive here (dwItemType = LVCDI_GROUP, dwItemSpec
            # always 0); the group is resolved from the reported rectangle.
            if dc.dwItemType == DWORD(LVCDI_GROUP):
              return drawGroupHeader(dc)
            return CDRF_NOTIFYITEMDRAW
          elif stage == CDDS_ITEMPREPAINT:
            # Data rows: default painting keeps the checkbox visuals.
            return CDRF_DODEFAULT
          else: discard
      elif code == NM_CLICK:
        # Handled by the ListView subclass (listSubclass) instead.
        discard
    return 0

  of WM_CTLCOLORSTATIC:
    let dc = cast[HDC](wParam)
    SetBkMode(dc, TRANSPARENT)
    discard SetTextColor(dc, GetSysColor(COLOR_WINDOWTEXT))
    return cast[LRESULT](GetSysColorBrush(COLOR_BTNFACE))

  of WM_SETFOCUS:
    if ghList != 0:
      discard SetFocus(ghList)
    return 0

  of WM_CLOSE:
    if gDirty:
      if not confirm("You have unapplied changes.\n\nClose anyway and discard them?",
          "Unsaved changes"):
        return 0
    DestroyWindow(hwnd)
    return 0

  of WM_DESTROY:
    PostQuitMessage(0)
    return 0

  else:
    return DefWindowProcW(hwnd, msg, wParam, lParam)

# ---------------------------------------------------------------------------
# Layout
# ---------------------------------------------------------------------------

proc buildUi(hwnd: HWND) =
  gHwnd = hwnd
  ghFont = cast[HFONT](GetStockObject(DEFAULT_GUI_FONT))
  # Slightly larger, bold font for the group-header titles.
  gHeaderFont = CreateFontW(-14, 0, 0, 0, FW_SEMIBOLD, 0, 0, 0,
    DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
    CLEARTYPE_QUALITY, DEFAULT_PITCH or FF_DONTCARE, "Segoe UI")
  if gHeaderFont == 0:
    gHeaderFont = ghFont

  # --- status label ------------------------------------------------------
  ghStatus = createControl("STATIC", "", SS_LEFT,
    Margin, 8, InnerW, 18, ID_STATUS, hwnd)

  # --- list view ---------------------------------------------------------
  var icc: TINITCOMMONCONTROLSEX
  icc.dwSize = DWORD(sizeof(TINITCOMMONCONTROLSEX))
  icc.dwICC = ICC_LISTVIEW_CLASSES or ICC_STANDARD_CLASSES
  discard InitCommonControlsEx(addr icc)

  ghList = CreateWindowExW(WS_EX_CLIENTEDGE, "SysListView32", "",
    WS_CHILD or WS_VISIBLE or LVS_REPORT or LVS_SHOWSELALWAYS,
    Margin, 32, InnerW, 300, hwnd, cast[HMENU](ID_LIST), gInstance, nil)

  ListView_SetExtendedListViewStyle(ghList,
    LVS_EX_CHECKBOXES or LVS_EX_FULLROWSELECT or LVS_EX_GRIDLINES or
    LVS_EX_DOUBLEBUFFER or LVS_EX_INFOTIP)
  ListView_EnableGroupView(ghList, 1)
  # Let group headers act as master checkboxes (see listSubclass).
  let sub = SetWindowSubclass(ghList, listSubclass, 1, 0)
  dbg("subclass=" & $sub & " hwnd=" & $ghList)
  # Sum 815 fits within InnerW minus the client-edge border and the vertical
  # scrollbar, so the grid fills the view without a horizontal scrollbar.
  addColumn(ghList, 0, "Policy", 285)
  addColumn(ghList, 1, "Group", 145)
  addColumn(ghList, 2, "Registry value", 238)
  addColumn(ghList, 3, "State", 147)

  # --- buttons -----------------------------------------------------------
  discard createControl("BUTTON", "Refresh", BS_PUSHBUTTON,
    Margin, 340, 90, 28, ID_BTN_REFRESH, hwnd)
  discard createControl("BUTTON", "Check all", BS_PUSHBUTTON,
    110, 340, 90, 28, ID_BTN_CHECKALL, hwnd)
  discard createControl("BUTTON", "Clear all", BS_PUSHBUTTON,
    208, 340, 90, 28, ID_BTN_CLEARALL, hwnd)
  discard createControl("BUTTON", "Revert all", BS_PUSHBUTTON,
    306, 340, 90, 28, ID_BTN_REVERTALL, hwnd)

  discard createControl("BUTTON", "Apply checked", BS_DEFPUSHBUTTON,
    ClientW - Margin - 268, 340, 130, 28, ID_BTN_APPLY, hwnd)
  discard createControl("BUTTON", "Revert checked", BS_PUSHBUTTON,
    ClientW - Margin - 130, 340, 130, 28, ID_BTN_REVERT, hwnd)

  # --- DNS group box -----------------------------------------------------
  # Inner content is inset InnerPad px from the group box on BOTH sides:
  #   group box: x = Margin .. Margin + InnerW  (12 .. 888)
  #   content:   x = 24 .. 876                 (852 px wide)
  const InnerPad = 12
  let gx = Margin + InnerPad            # 24
  let gw = InnerW - 2 * InnerPad        # 852

  discard createControl("BUTTON", "Secure DNS (DNS-over-HTTPS)",
    BS_GROUPBOX or WS_GROUP, Margin, 378, InnerW, 128, IDC_STATIC, hwnd)

  # Row 1: two equal columns spanning the full inner width (gap between them).
  let colW = (gw - 24) div 2            # 414
  let col2 = gx + colW + 24             # 462
  discard createControl("STATIC", "Mode:", SS_LEFT, gx, 405, 80, 18, IDC_STATIC, hwnd)
  ghMode = createControl("COMBOBOX", "", CBS_DROPDOWNLIST or WS_TABSTOP,
    gx + 84, 402, colW - 84, 240, ID_DNS_MODE, hwnd)

  discard createControl("STATIC", "Provider:", SS_LEFT, col2, 405, 75, 18, IDC_STATIC, hwnd)
  ghProvider = createControl("COMBOBOX", "", CBS_DROPDOWNLIST or WS_TABSTOP,
    col2 + 84, 402, colW - 84, 240, ID_DNS_PROVIDER, hwnd)

  # Row 2: label + template edit + buttons, right-aligned to the same edge.
  discard createControl("STATIC", "Template URL:", SS_LEFT, gx, 435, 110, 18, IDC_STATIC, hwnd)
  ghTemplate = createControl("EDIT", "", WS_BORDER or WS_TABSTOP or ES_AUTOHSCROLL,
    gx + 118, 432, gw - 118 - 288 - 8, 24, ID_DNS_TEMPLATE, hwnd)

  discard createControl("BUTTON", "Apply DNS", BS_PUSHBUTTON,
    gx + gw - 288, 431, 130, 26, ID_DNS_APPLY, hwnd)
  discard createControl("BUTTON", "Revert DNS", BS_PUSHBUTTON,
    gx + gw - 148, 431, 148, 26, ID_DNS_REVERT, hwnd)

  ghHint = createControl("STATIC", "", SS_LEFT, gx, 464, gw, 28, ID_DNS_HINT, hwnd)

  # --- apply the GUI font to everything ----------------------------------
  var h = GetWindow(hwnd, GW_CHILD)
  while h != 0:
    setFont(h)
    h = GetWindow(h, GW_HWNDNEXT)

  gLoaded = true
  refreshAll()

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

proc main() =
  gInstance = GetModuleHandleW(nil)
  gStore = chooseStore()

  var wc: WNDCLASSEXW
  wc.cbSize = int32(sizeof(WNDCLASSEXW))
  wc.style = CS_HREDRAW or CS_VREDRAW
  wc.lpfnWndProc = WndProc
  wc.hInstance = gInstance
  wc.hIcon = LoadIconW(gInstance, MAKEINTRESOURCE(1))
  wc.hCursor = LoadCursorW(0, IDC_ARROW)
  wc.hbrBackground = cast[HBRUSH](COLOR_BTNFACE + 1)
  wc.lpszClassName = "BraveDeBloaterWnd"

  if RegisterClassExW(addr wc) == 0:
    messageError("Failed to register window class.")
    return

  # Fixed-size window (no resize border). Size it so the client area is
  # exactly ClientW x ClientH, which keeps left/right padding symmetric.
  let style = DWORD(WS_OVERLAPPED or WS_CAPTION or WS_SYSMENU or WS_MINIMIZEBOX)
  var wr = RECT(left: 0, top: 0, right: int32(ClientW), bottom: int32(ClientH))
  discard AdjustWindowRectEx(addr wr, style, 0, 0)
  gHwnd = CreateWindowExW(0, "BraveDeBloaterWnd", "Brave DeBloater",
    style, CW_USEDEFAULT, CW_USEDEFAULT,
    wr.right - wr.left, wr.bottom - wr.top, 0, 0, gInstance, nil)

  if gHwnd == 0:
    messageError("Failed to create window.")
    gStore.close()
    return

  buildUi(gHwnd)

  discard ShowWindow(gHwnd, SW_SHOW)
  discard UpdateWindow(gHwnd)

  var msg: MSG
  while GetMessageW(addr msg, 0, 0, 0) > 0:
    discard TranslateMessage(addr msg)
    discard DispatchMessageW(addr msg)

  gStore.close()

when isMainModule:
  main()