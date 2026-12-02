-- Диктовка для Hammerspoon: клавиши, плашка у выреза камеры, автовставка.
-- Подключается одной строкой в ~/.hammerspoon/init.lua: dofile("<папка репозитория>/dictation.lua")
-- (её дописывает install.sh). Инструкция — README.md.

hs.autoLaunch(true) -- без автозапуска диктовка пропадёт после перезагрузки
hs.hotkey.setLogLevel("warning") -- без строк в консоли на каждое включение Esc
-- Модули грузятся лениво с print в консоль; в колбэке это может упасть — грузим заранее
local _ = { hs.application, hs.alert, hs.axuielement, hs.canvas, hs.eventtap, hs.mouse, hs.screen, hs.sound, hs.task, hs.timer }

-- Клавиша микрофона в верхнем ряду MacBook (F5, HID consumer 0xCF) → F18: она запускает эту
-- диктовку вместо системной. Переназначение живёт до перелогина, поэтому ставится при каждой
-- загрузке. hidutil заменяет весь список переназначений, поэтому чужие не трогаем:
-- если они есть, F5 остаётся как есть, работает ⌃⌥D.
local MIC_KEY = 0xC000000CF -- 51539607759
local mapping = hs.execute("hidutil property --get UserKeyMapping")
if not mapping:find("HIDKeyboardModifierMappingSrc") or mapping:find(tostring(MIC_KEY)) then
  hs.execute([[hidutil property --set '{"UserKeyMapping":[{"HIDKeyboardModifierMappingSrc":0xC000000CF,"HIDKeyboardModifierMappingDst":0x70000006D}]}']])
end

------------------------------------------------------------------------
-- Диктовка: ⌃⌥D или клавиша микрофона.
--   Короткое нажатие — начать запись; ещё нажатие или клик по плашке — распознать.
--   Удержание — push-to-talk: запись, пока держишь, отпустил — распознаётся.
--   Esc во время записи — отменить.
-- Говорить после звука Tink: он звучит, когда микрофон реально начал писать.
-- Текст вставляется у каретки и остаётся в буфере. Автовставке нужен Accessibility
-- для Hammerspoon; без него текст только в буфере.
-- Вся работа со звуком и моделью — в dictate.sh, здесь клавиши и плашка.
------------------------------------------------------------------------
-- Папка диктовки — там, где лежит этот файл
local DIR = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$")
local dictate = DIR .. "/dictate.sh"
local HOLD_SEC = 0.4 -- дольше — push-to-talk, короче — переключатель
-- Забытая запись останавливается и распознаётся сама; за WARN_SEC до конца время краснеет.
-- Страховка на случай зависания Hammerspoon — предел в самом rec (MAX_REC_SEC в dictate.sh, 5:30)
local MAX_SEC, WARN_SEC = 300, 30
local CACHE = os.getenv("HOME") .. "/Library/Caches/dictate"
local WAV = CACHE .. "/rec.wav"

-- Ошибки в колбэках Hammerspoon не видны: пишем их в файл
local function logError(err)
  local f = io.open(CACHE .. "/hammerspoon.log", "a")
  if f then
    f:write(os.date("%F %T "), tostring(err), "\n")
    f:close()
  end
end

local function safe(fn)
  return function(...)
    local ok, res = xpcall(fn, debug.traceback, ...)
    if not ok then logError(res) end
    return ok and res
  end
end

local state = nil -- nil | "recording" | "busy"
local live = false -- микрофон отдал первые данные: с этого момента запись слышит речь
local targetApp = nil -- приложение, куда вставлять: активное в момент остановки
local pressedAt = nil
local startedByPress = false -- текущее нажатие начало запись (для push-to-talk)
local recTask = nil
local recLastLine = nil -- последняя не-индикаторная строка rec: текст ошибки старта
local jobTask = nil -- stop/cancel: hs.task без живой ссылки собирает GC, и колбэк не приходит
local escHotkey = nil
local stopRecording

------------------------------------------------------------------------
-- Плашка в стиле Dynamic Island: чёрная, «вырастает» из выреза камеры вниз.
-- Верх плашки заходит под строку меню и сливается с вырезом; на внешнем мониторе
-- это такая же капсула сверху по центру.
-- Запись: точка (серая, пока микрофон открывается; красная и «дышит», когда пишет),
-- эквалайзер по уровню голоса, время. Обновляется по индикатору rec -S, без опроса.
-- Распознавание: столбики бегут волной (анимация живёт только эти 1–2 секунды).
-- Итог: ✓ / ✕ с текстом, через секунду плашка гаснет.
------------------------------------------------------------------------
local BODY_H = 38 -- высота видимой части под строкой меню
local RADIUS = 18
local BARS, BAR_W, BAR_GAP, BAR_MIN, BAR_MAX = 18, 3, 3, 3, 20
-- Раскладка симметрична: поле MARGIN слева от свечения точки и справа от «esc»
local MARGIN = 20
local DOT_ZONE = 24 -- диаметр свечения точки на максимуме
local DOT_X = MARGIN + DOT_ZONE / 2
local BARS_X = MARGIN + DOT_ZONE + 10
local TIME_X = BARS_X + BARS * (BAR_W + BAR_GAP) - BAR_GAP + 12
local TIME_W, HINT_W = 38, 24
local HINT_X = TIME_X + TIME_W + 4
local REC_W = HINT_X + HINT_W + MARGIN
local COLOR = {
  bg = { white = 0, alpha = 1 },
  text = { white = 1, alpha = 0.95 },
  dim = { white = 1, alpha = 0.4 },
  bar = { white = 1, alpha = 0.9 },
  grey = { white = 0.55, alpha = 1 },
  red = { red = 1, green = 0.27, blue = 0.23 },
  amber = { red = 1, green = 0.74, blue = 0.18 },
  green = { red = 0.30, green = 0.85, blue = 0.45 },
}
local function rgba(c, a)
  if c.white then return { white = c.white, alpha = a } end
  return { red = c.red, green = c.green, blue = c.blue, alpha = a }
end

-- Индексы элементов плашки записи
local E_GLOW, E_DOT, E_BAR1 = 2, 3, 4
local E_TIME, E_HINT = E_BAR1 + BARS, E_BAR1 + BARS + 1

local pill, anim, hideTimer = nil, nil, nil
local clickTap, dismissKey = nil, nil -- живут, пока висит плашка с текстом в буфере
local recPill = nil -- плашка записи: время и эквалайзер обновляются только в ней
local top = 0 -- высота строки меню: видимая часть плашки начинается под ней
local levels, smooth, peak = {}, 0, 0.35

local function clearPill(fade)
  if anim then anim:stop() end
  if hideTimer then hideTimer:stop() end
  if clickTap then clickTap:stop() end
  if dismissKey then dismissKey:disable() end
  anim, hideTimer, clickTap = nil, nil, nil
  if pill then
    if fade then pill:delete(fade) else pill:delete() end
  end
  pill = nil
end

local function pillFrame(w, bodyH)
  local s = hs.screen.mainScreen()
  local full = s:fullFrame()
  top = s:frame().y - full.y
  return { x = full.x + (full.w - w) / 2, y = full.y, w = w, h = top + (bodyH or BODY_H) }
end

local function newPill(w)
  clearPill()
  local c = hs.canvas.new(pillFrame(w))
  c:level(hs.canvas.windowLevels.overlay) -- выше строки меню
  c:behaviorAsLabels({ "canJoinAllSpaces", "stationary" })
  -- Верхние скругления уходят за край холста: плашка прилегает к краю экрана, низ скруглён
  c:appendElements({
    type = "rectangle", action = "fill", fillColor = COLOR.bg,
    frame = { x = 0, y = -RADIUS, w = w, h = top + BODY_H + RADIUS },
    roundedRectRadii = { xRadius = RADIUS, yRadius = RADIUS },
  })
  pill = c
  return c
end

local function midY(h) return top + (BODY_H - h) / 2 end

local function barFrame(i, v)
  local h = BAR_MIN + v * (BAR_MAX - BAR_MIN)
  return { x = BARS_X + (i - 1) * (BAR_W + BAR_GAP), y = midY(h), w = BAR_W, h = h }
end

local function showRecordingPill()
  local c = newPill(REC_W)
  local cy = top + BODY_H / 2
  c:appendElements(
    { type = "circle", action = "fill", fillColor = rgba(COLOR.red, 0), center = { x = DOT_X, y = cy }, radius = 7 },
    { type = "circle", action = "fill", fillColor = COLOR.grey, center = { x = DOT_X, y = cy }, radius = 5 }
  )
  levels, smooth, peak = {}, 0, 0.35
  for i = 1, BARS do
    levels[i] = 0
    c:appendElements({ type = "rectangle", action = "fill", fillColor = rgba(COLOR.bar, 0.35),
      roundedRectRadii = { xRadius = 1.5, yRadius = 1.5 }, frame = barFrame(i, 0) })
  end
  c:appendElements(
    { type = "text", text = "0:00", textColor = COLOR.text, textSize = 13, textFont = "Menlo",
      textAlignment = "center", frame = { x = TIME_X, y = midY(17), w = TIME_W, h = 18 } },
    { type = "text", text = "esc", textColor = COLOR.dim, textSize = 11,
      textAlignment = "center", frame = { x = HINT_X, y = midY(14), w = HINT_W, h = 16 } }
  )
  c:canvasMouseEvents(false, true)
  c:mouseCallback(safe(function() stopRecording() end))
  c:show(0.12)
  recPill = c
end

-- Микрофон начал писать: красная точка, яркие столбики, звук — можно говорить
local function goLive()
  live = true
  hs.sound.getByName("Tink"):play()
  if not pill then return end
  pill[E_DOT].fillColor = COLOR.red
  for i = 1, BARS do pill[E_BAR1 + i - 1].fillColor = COLOR.bar end
end

-- Уровень последних 0,1 с записи прямо из wav, 0..1 по шкале -62..-22 дБ.
-- Индикатор sox для этого слишком грубый: тихая речь на его шкале — ноль делений.
local function tailLevel()
  local f = io.open(WAV, "rb")
  if not f then return 0 end
  local size = f:seek("end")
  local n = 3200 -- 0,1 с: 16 кГц, 16 бит, моно
  if size < 44 + n then
    f:close()
    return 0
  end
  local pos = size - n
  pos = pos - (pos - 44) % 2 -- на границу сэмпла после 44-байтного заголовка
  f:seek("set", pos)
  local data = f:read(n)
  f:close()
  local sum, cnt = 0, 0
  for i = 1, #data - 1, 2 do
    local v = string.unpack("<i2", data, i)
    sum, cnt = sum + v * v, cnt + 1
  end
  local db = 20 * math.log(math.sqrt(sum / cnt) / 32768 + 1e-9, 10)
  return math.max(0, math.min(1, (db + 62) / 40))
end

-- Новый замер: эквалайзер сдвигается влево, точка «дышит».
-- Масштаб подстраивается под максимум последних секунд, чтобы и шёпот был виден.
local function pushLevel(raw)
  if not pill or pill ~= recPill or state ~= "recording" then return end
  smooth = smooth * 0.4 + raw * 0.6
  peak = math.max(smooth, peak * 0.97, 0.35)
  local v = math.max(0, math.min((smooth - 0.12) / (peak - 0.12), 1))
  table.remove(levels, 1)
  levels[BARS] = v
  for i = 1, BARS do pill[E_BAR1 + i - 1].frame = barFrame(i, levels[i]) end
  pill[E_GLOW].radius = 7 + 5 * v
  pill[E_GLOW].fillColor = rgba(COLOR.red, 0.12 + 0.3 * v)
end

local function setTime(sec)
  if not (pill and pill == recPill and state == "recording") then return end
  pill[E_TIME].text = string.format("%d:%02d", sec // 60, sec % 60)
  if sec >= MAX_SEC - WARN_SEC then pill[E_TIME].textColor = COLOR.red end
  if sec >= MAX_SEC then stopRecording() end
end

local function showBusyPill()
  if not pill then return end
  pill[E_DOT].fillColor = COLOR.amber
  pill[E_GLOW].radius = 9
  pill[E_GLOW].fillColor = rgba(COLOR.amber, 0.25)
  -- Справа «распознаю» на месте времени и esc, чтобы плашка не перекашивалась влево
  pill[E_HINT].text = ""
  pill[E_TIME].text = "распознаю"
  pill[E_TIME].textFont = nil
  pill[E_TIME].textSize = 11
  pill[E_TIME].textColor = COLOR.dim
  pill[E_TIME].frame = { x = TIME_X, y = midY(14), w = HINT_X + HINT_W - TIME_X, h = 16 }
  local t0 = hs.timer.secondsSinceEpoch()
  anim = hs.timer.doEvery(1 / 30, safe(function()
    local t = hs.timer.secondsSinceEpoch() - t0
    for i = 1, BARS do
      local v = 0.15 + 0.55 * (0.5 + 0.5 * math.sin(t * 7 - i * 0.55))
      pill[E_BAR1 + i - 1].frame = barFrame(i, v)
      pill[E_BAR1 + i - 1].fillColor = COLOR.amber
    end
  end))
end

local function showResultPill(icon, color, text)
  local c = newPill(240)
  c:appendElements(
    { type = "text", text = icon, textColor = color, textSize = 15, frame = { x = 0, y = 0, w = 1000, h = 22 } },
    { type = "text", text = text, textColor = COLOR.text, textSize = 13, frame = { x = 0, y = 0, w = 1000, h = 18 } }
  )
  -- Значок и текст — одна группа по центру плашки
  local iconW = c:minimumTextSize(2, icon).w
  local textW = math.min(c:minimumTextSize(3, text).w, 460)
  local groupW = iconW + 8 + textW
  local w = math.max(groupW + 2 * MARGIN, REC_W)
  local x0 = (w - groupW) / 2
  c[2].frame = { x = x0, y = midY(20), w = iconW, h = 22 }
  c[3].frame = { x = x0 + iconW + 8, y = midY(17), w = textW, h = 18 }
  c[1].frame = { x = 0, y = -RADIUS, w = w, h = top + BODY_H + RADIUS }
  c:frame(pillFrame(w))
  c:show(0.08)
  hideTimer = hs.timer.doAfter(1.4, safe(function() clearPill(0.35) end))
end

-- Вставлять было некуда: весь текст остаётся на экране, пока не кликнешь куда угодно или не нажмёшь Esc.
-- Длинный текст: плашка растёт до STICKY_LINES строк, дальше текст прокручивается колесом/трекпадом,
-- когда курсор над плашкой: у краёв текст растворяется (значит, там ещё есть), справа тонкая
-- полоска прокрутки. Клики и прокрутку слушает hs.eventtap только на это время; если macOS его
-- не даёт, плашка гаснет через 20 с, но не пока курсор над ней.
local STICKY_W, STICKY_LINES = 480, 10
local E_ST_HINT, E_ST_CLIP, E_ST_TEXT = 2, 3, 4
local E_ST_FADE_TOP, E_ST_FADE_BOTTOM, E_ST_BAR = 6, 7, 8
local FADE_H = 22

-- Перенос по словам под ширину: canvas меряет текст только в одну строку, а для прокрутки
-- нужна точная высота. Переносы вставляются явно, поэтому рисуется ровно столько строк, сколько посчитано.
local function wrapLines(c, idx, text, maxW)
  local spaceW = c:minimumTextSize(idx, "a a").w - c:minimumTextSize(idx, "aa").w
  local out, cur, curW = {}, nil, 0
  for word in text:gmatch("%S+") do
    local w = c:minimumTextSize(idx, word).w
    if cur and curW + spaceW + w <= maxW then
      cur, curW = cur .. " " .. word, curW + spaceW + w
    else
      if cur then out[#out + 1] = cur end
      cur, curW = word, w
    end
  end
  if cur then out[#out + 1] = cur end
  return out
end

local function showStickyPill(text)
  local textW = STICKY_W - 2 * MARGIN
  local c = newPill(STICKY_W)
  c:appendElements(
    { type = "text", text = "в буфере — вставь ⌘V", textColor = COLOR.dim, textSize = 11,
      textAlignment = "center", frame = { x = MARGIN, y = 0, w = textW, h = 15 } },
    { type = "rectangle", action = "clip", frame = { x = 0, y = 0, w = 1, h = 1 } },
    { type = "text", text = text, textColor = COLOR.text, textSize = 13, textAlignment = "center",
      frame = { x = MARGIN, y = 0, w = textW, h = 18 } },
    { type = "resetClip" },
    -- Градиенты: угол 90 на холсте Hammerspoon идёт сверху вниз (первый цвет — у верхнего края)
    { type = "rectangle", action = "skip", fillGradient = "linear", fillGradientAngle = 90,
      fillGradientColors = { COLOR.bg, rgba(COLOR.bg, 0) }, frame = { x = 0, y = 0, w = 1, h = 1 } },
    { type = "rectangle", action = "skip", fillGradient = "linear", fillGradientAngle = 90,
      fillGradientColors = { rgba(COLOR.bg, 0), COLOR.bg }, frame = { x = 0, y = 0, w = 1, h = 1 } },
    { type = "rectangle", action = "skip", fillColor = { white = 1, alpha = 0.28 },
      roundedRectRadii = { xRadius = 1.5, yRadius = 1.5 }, frame = { x = 0, y = 0, w = 1, h = 1 } }
  )
  local wrapped = wrapLines(c, E_ST_TEXT, text, textW - 8)
  local lineH = c:minimumTextSize(E_ST_TEXT, "Аg").h
  local textH = #wrapped * lineH + 4
  local viewH = math.min(textH, STICKY_LINES * lineH + 4)
  local scrollable = textH > viewH
  local viewY = 12 + 15 + 4 -- от верха видимой части плашки
  local bodyH = viewY + viewH + 12
  local offset, maxOffset = 0, textH - viewH

  local function layoutText()
    c[E_ST_TEXT].frame = { x = MARGIN, y = top + viewY - offset, w = textW, h = textH }
    if not scrollable then return end
    local y0 = top + viewY
    c[E_ST_FADE_TOP].frame = { x = MARGIN, y = y0, w = textW, h = FADE_H }
    c[E_ST_FADE_TOP].action = offset > 0 and "fill" or "skip"
    c[E_ST_FADE_BOTTOM].frame = { x = MARGIN, y = y0 + viewH - FADE_H, w = textW, h = FADE_H }
    c[E_ST_FADE_BOTTOM].action = offset < maxOffset and "fill" or "skip"
    local barH = math.max(16, viewH * viewH / textH)
    c[E_ST_BAR].frame = { x = STICKY_W - MARGIN / 2 - 1.5, y = y0 + (viewH - barH) * offset / maxOffset, w = 3, h = barH }
    c[E_ST_BAR].action = "fill"
  end
  c[E_ST_HINT].text = "в буфере — вставь ⌘V"
  c[E_ST_HINT].frame = { x = MARGIN, y = top + 12, w = textW, h = 15 }
  c[E_ST_CLIP].frame = { x = MARGIN, y = top + viewY, w = textW, h = viewH }
  c[E_ST_TEXT].text = table.concat(wrapped, "\n")
  layoutText()
  c[1].frame = { x = 0, y = -RADIUS, w = STICKY_W, h = top + bodyH + RADIUS }
  c:frame(pillFrame(STICKY_W, bodyH))

  local dismiss = safe(function() clearPill(0.25) end)
  local fallback = false -- eventtap не включился: страхуемся таймером
  local function armFallback()
    if hideTimer then hideTimer:stop() end
    hideTimer = hs.timer.doAfter(20, dismiss)
  end
  c:canvasMouseEvents(false, true, true)
  c:mouseCallback(safe(function(_, msg)
    if msg == "mouseUp" then
      dismiss()
    elseif msg == "mouseEnter" and hideTimer and fallback then
      hideTimer:stop() -- пока читаешь, не гаснет
    elseif msg == "mouseExit" and fallback then
      armFallback()
    end
  end))
  c:show(0.08)
  dismissKey = dismissKey or hs.hotkey.new({}, "escape", dismiss)
  dismissKey:enable()

  local types = hs.eventtap.event.types
  clickTap = hs.eventtap.new({ types.leftMouseDown, types.rightMouseDown, types.scrollWheel }, function(e)
    if e:getType() == types.scrollWheel then
      local m, f = hs.mouse.absolutePosition(), c:frame()
      local inside = m.x >= f.x and m.x <= f.x + f.w and m.y >= f.y and m.y <= f.y + f.h
      if not (inside and scrollable) then return false end
      local dy = e:getProperty(hs.eventtap.event.properties.scrollWheelEventPointDeltaAxis1)
      offset = math.max(0, math.min(maxOffset, offset - dy))
      layoutText()
      return true -- прокрутка над плашкой не уходит в окно под ней
    end
    -- Не удалять плашку внутри обработчика события; таймер — в переменной, иначе его соберёт GC
    if hideTimer then hideTimer:stop() end
    hideTimer = hs.timer.doAfter(0, dismiss)
    return false -- клик проходит дальше, куда шёл
  end)
  if not clickTap:start():isEnabled() then
    fallback = true
    armFallback()
  end
end

------------------------------------------------------------------------
-- Запись и распознавание
------------------------------------------------------------------------
local function preview(text, n)
  return utf8.len(text) > n and (text:sub(1, utf8.offset(text, n) - 1) .. "…") or text
end

local function trim(s)
  return (s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

-- Индикатор sox («In:0.00% 00:00:03.21 [00:00:00.00] Out:51.2k [ ...») приходит ~8 раз в секунду:
-- по нему обновляются время и эквалайзер; первое ненулевое Out — микрофон начал писать.
-- Остальные строки — заголовок rec или текст ошибки.
local function onRecOutput(_, _, stdErr)
  local tick = false
  for line in (stdErr or ""):gmatch("[^\r\n]+") do
    local m, s = line:match("^In:%S+%s+%d+:(%d+):(%d+)")
    if m then
      setTime(tonumber(m) * 60 + tonumber(s))
      tick = true
      if not live and state == "recording" and not line:match("Out:0%s") then goLive() end
    elseif line ~= "" then
      recLastLine = line
    end
  end
  if tick and live then pushLevel(tailLevel()) end
  return true
end

local function finish()
  state = nil
  recTask = nil
  escHotkey:disable()
end

-- true — вставлено у каретки; false — только в буфере (нет доступа, сменилось приложение или нет поля)
-- Есть ли в фокусе поле с кареткой. Вслепую ⌘V нажимать нельзя: без поля текст просто пропадает,
-- а на рабочем столе Finder вставляет его как файл. Поле ввода сообщает позицию курсора
-- (AXSelectedTextRange) — так отвечают редакторы, терминалы и поля в браузере.
-- Нет фокуса или он не на тексте (страница браузера без поля, рабочий стол) — не вставляем.
local TEXT_ROLES = { AXTextField = true, AXTextArea = true, AXComboBox = true, AXSearchField = true }

-- Приложения на Electron (Slack, Discord, Obsidian и т. п.) молчат о своих полях, пока их не попросить:
-- AXManualAccessibility = true. Включаем в начале записи — к концу распознавания дерево элементов
-- уже готово. Обычным приложениям атрибут неизвестен, ошибка гасится pcall.
local function enableAppAccessibility(app)
  if not app then return end
  pcall(function()
    require("hs.axuielement").applicationElement(app):setAttributeValue("AXManualAccessibility", true)
  end)
end

local function focusIsText(front)
  local ax = require("hs.axuielement")
  local el = ax.systemWideElement():attributeValue("AXFocusedUIElement")
  if not el and front then el = ax.applicationElement(front):attributeValue("AXFocusedUIElement") end
  if not el then return false end
  if TEXT_ROLES[el:attributeValue("AXRole")] then return true end
  for _, name in ipairs(el:attributeNames() or {}) do
    if name == "AXSelectedTextRange" then return true end
  end
  return false
end

local function paste()
  local front = hs.application.frontmostApplication()
  if not (hs.accessibilityState(false) and front and targetApp and front:pid() == targetApp:pid()) then
    return false
  end
  local ok, isText = pcall(focusIsText, front)
  if ok and isText then
    hs.eventtap.keyStroke({ "cmd" }, 9) -- клавиша V по коду: буква зависит от раскладки
    return true
  end
  return false
end

stopRecording = function()
  if state ~= "recording" then return end
  state = "busy"
  targetApp = hs.application.frontmostApplication()
  escHotkey:disable()
  hs.sound.getByName("Pop"):play()
  showBusyPill()
  jobTask = hs.task.new(dictate, safe(function(code, out, err)
    finish()
    out, err = trim(out), trim(err)
    if code ~= 0 then
      showResultPill("✕", COLOR.red, err ~= "" and err or "ошибка распознавания")
    elseif paste() then
      showResultPill("✓", COLOR.green, preview(out, 48))
    else
      showStickyPill(out)
    end
  end), { "stop" })
  jobTask:start()
end

local function startRecording()
  enableAppAccessibility(hs.application.frontmostApplication())
  state = "recording"
  live = false
  recLastLine = nil
  recTask = hs.task.new(dictate, safe(function(code)
    if state ~= "recording" then return end
    -- rec вышел сам с кодом 0 — сработал предел длины в dictate.sh: распознаём записанное
    if code == 0 then
      stopRecording()
      return
    end
    -- иначе ошибка старта или пропал микрофон
    local msg = recLastLine or ("код " .. code)
    finish()
    showResultPill("✕", COLOR.red, msg)
  end), safe(onRecOutput), { "record" })
  recTask:start()
  showRecordingPill()
  escHotkey:enable()
end

local function cancelRecording()
  if state ~= "recording" then return end
  state = "busy"
  jobTask = hs.task.new(dictate, safe(function()
    finish()
    showResultPill("✕", COLOR.dim, "Отменено")
  end), { "cancel" })
  jobTask:start()
end

local function onPress()
  pressedAt = hs.timer.secondsSinceEpoch()
  startedByPress = state == nil
  if state == nil then
    startRecording()
  elseif state == "recording" then
    stopRecording()
  end
end

local function onRelease()
  local held = pressedAt and hs.timer.secondsSinceEpoch() - pressedAt or 0
  if startedByPress and held >= HOLD_SEC then stopRecording() end
  startedByPress = false
end

escHotkey = hs.hotkey.new({}, "escape", safe(cancelRecording))

-- Запись, оставшаяся от прошлой загрузки конфига, без плашки: гасим
jobTask = hs.task.new(dictate, nil, { "cancel" })
jobTask:start()

hs.hotkey.bind({ "ctrl", "alt" }, "D", safe(onPress), safe(onRelease))
hs.hotkey.bind({}, "f18", safe(onPress), safe(onRelease))
