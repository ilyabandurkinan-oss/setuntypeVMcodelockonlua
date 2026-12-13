--[[
	Step-by-step visual monitor.

	A Derma panel that steps the machine one syllable at a time and
	shows everything the real machine would show:

	  * program counter, cycle count, next/last instruction
	  * the 18-digit operand stack (top word as colour-coded digits)
	  * the return stack
	  * the hot memory page and the cells the lock uses
	  * a code window with decoded opcodes
	  * the VM output, typed out at the speed of EMIT instructions

	Speed is in cycles per second (1..240).  One cycle is one syllable.
]]

CodeLock = CodeLock or {}
local T = CodeLock.Num

surface.CreateFont("CodeMono", { font = "Consolas", size = 15, weight = 500, antialias = true })
surface.CreateFont("CodeMonoSmall", { font = "Consolas", size = 12, antialias = true })
surface.CreateFont("CodeMonoTiny", { font = "Consolas", size = 9, antialias = true })
surface.CreateFont("CodeTitle", { font = "Consolas", size = 19, weight = 700, antialias = true })
surface.CreateFont("CodeSection", { font = "Consolas", size = 13, weight = 700, antialias = true })

local C = {
	bg      = Color(5, 9, 7, 250),
	panel   = Color(9, 18, 12, 255),
	panel2  = Color(12, 24, 16, 255),
	line    = Color(36, 82, 52, 255),
	line2   = Color(24, 50, 34, 255),
	text    = Color(170, 255, 195),
	dim     = Color(88, 150, 108),
	dark    = Color(20, 34, 25),
	pos     = Color(46, 170, 96),
	neg     = Color(185, 58, 58),
	zero    = Color(52, 64, 58),
	amber   = Color(190, 140, 52),
	accent  = Color(110, 205, 255),
	warn    = Color(255, 190, 80),
	out     = Color(215, 255, 225),
	white   = Color(245, 255, 248),
}

local BASIC_NAMES = {
	[0] = "NOP", [1] = "ADD", [2] = "SUB", [3] = "MUL", [4] = "DIV",
	[5] = "DUP", [6] = "DROP", [7] = "SWAP", [8] = "CMP",
	[9] = "JMP", [10] = "JZ", [11] = "JN", [12] = "JP", [13] = "CALL",
	[-1] = "NEG", [-2] = "ABS", [-3] = "OVER", [-4] = "ROT",
	[-5] = "STORE", [-6] = "FETCH", [-7] = "RET", [-8] = "HALT",
}
local SERVICE_NAMES = { [0] = "LIT", [1] = "OUT", [2] = "IN", [3] = "EMIT" }
local MACRO_NAMES = { [0] = "ROT", [1] = "SQR", [2] = "MIX" }

local function digitChar(v)
	if v == 1 then return "1" end
	if v == -1 then return "T" end
	return "0"
end

local function digitString(word, count)
	local t = {}
	for i = count or T.WORD, 1, -1 do
		t[#t + 1] = digitChar(word[i])
	end
	return table.concat(t)
end

local function cellString(value)
	return digitString(T.intToDigits(value, 6), 6)
end

local function cellIsOp(value)
	local s = T.intToDigits(value, 6)
	return s[1] == 0 and s[2] == 0
end

-- decode the syllable at pc; returns mnemonic, digits, isOperation
local function decode(mem, pc)
	local value = mem[pc + 1] or 0
	local s = T.intToDigits(value, 6)

	if s[1] == 0 and s[2] == 0 then
		local opType = s[3]
		local opcode = s[4] + 3 * s[5] + 9 * s[6]
		local name
		if opType == 0 then
			name = BASIC_NAMES[opcode] or ("OP" .. opcode)
		elseif opType == 1 then
			name = SERVICE_NAMES[opcode] or ("SVC" .. opcode)
			if opcode == 0 then
				name = "LIT " .. tostring(mem[pc + 2] or 0)
			end
		elseif opType == -1 then
			name = MACRO_NAMES[opcode] or ("MAC" .. opcode)
		else
			name = "TYPE" .. tostring(opType) .. ":" .. tostring(opcode)
		end
		return name, s, true
	end

	local preg = s[2]
	local off = s[3] + 3 * s[4] + 9 * s[5] + 27 * s[6]
	return string.format("PUSH P[%d]%+d", preg, off), s, false
end

local function wrapText(text, font, maxWidth)
	surface.SetFont(font)
	local lines = {}
	local line = ""
	for i = 1, #text do
		local ch = text:sub(i, i)
		if ch == "\n" then
			lines[#lines + 1] = line
			line = ""
		else
			local test = line .. ch
			if surface.GetTextSize(test) > maxWidth and line ~= "" then
				lines[#lines + 1] = line
				line = ch
			else
				line = test
			end
		end
	end
	if line ~= "" or #lines == 0 then
		lines[#lines + 1] = line
	end
	return lines
end

local function drawDigitStrip(x, y, cw, ch, word, count, labelFont)
	for i = count or T.WORD, 1, -1 do
		local v = word[i]
		local col = (v == 1) and C.pos or (v == -1 and C.neg or C.zero)
		surface.SetDrawColor(col)
		surface.DrawRect(x, y, cw - 1, ch)
		if cw >= 10 then
			draw.SimpleText(digitChar(v), labelFont or "CodeMonoTiny",
				x + (cw - 1) / 2, y + ch / 2, C.text,
				TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
		end
		x = x + cw
	end
end

local function drawSection(x, y, w, h)
	surface.SetDrawColor(C.panel)
	surface.DrawRect(x, y, w, h)
	surface.SetDrawColor(C.line)
	surface.DrawOutlinedRect(x, y, w, h)
end

-- state ---------------------------------------------------------------------

local state = {
	vm = nil,
	password = "",
	speed = 4,
	running = false,
	credit = 0,
	lastPC = nil,
	lastOp = "-",
	error = nil,
}

local frame
local display
local controls
local entry
local speedSlider

local function vmStatus()
	local vm = state.vm
	if not vm then return "NO MACHINE", C.warn end
	if vm.error then return "ERROR", C.neg end
	if not vm.running then return "HALTED", C.accent end
	if state.running then return "RUNNING", C.pos end
	return "PAUSED", C.dim
end

local function stepOnce()
	local vm = state.vm
	if not vm or not vm.running then return false end

	state.lastPC = vm.pc
	state.lastOp = decode(vm.mem, vm.pc)
	vm:step()

	if not vm.running then
		state.running = false
	end
	return true
end

local function loadPassword(password)
	password = password or ""
	local ok, vm = pcall(CodeLock.createLockVM, password)
	if not ok then
		state.vm = nil
		state.error = tostring(vm)
		state.running = false
		return nil
	end
	state.vm = vm
	state.error = nil
	state.password = password
	state.running = false
	state.credit = 0
	state.lastPC = nil
	state.lastOp = "-"
	if IsValid(entry) then entry:SetValue(password) end
	return vm
end

local function setRunning(on)
	if not state.vm then return end
	if on and not state.vm.running then return end
	state.running = on and true or false
	state.credit = 0
end

local function setSpeed(cps)
	state.speed = math.Clamp(math.floor(cps + 0.5), 1, 240)
	state.credit = 0
end

-- drawing -------------------------------------------------------------------

-- after HALT the pc points one past the instruction; keep the monitor on the
-- instruction that actually ran so the code window does not highlight data
local function currentPC(vm)
	if not vm then return nil end
	if vm.running then return vm.pc end
	return state.lastPC or vm.pc
end

local function paintProcessor(w, h)
	local vm = state.vm
	local x = 20
	local y = 22

	draw.SimpleText("PROCESSOR", "CodeTitle", x, y, C.text)
	y = y + 30

	local function row(label, value, col)
		draw.SimpleText(label, "CodeMonoSmall", x, y + 2, C.dim)
		draw.SimpleText(value, "CodeMono", x + 76, y, col or C.text)
		y = y + 19
	end

	if vm then
		local showPC = currentPC(vm)
		local page = math.floor(showPC / T.PAGE_SIZE)
		local off = showPC % T.PAGE_SIZE
		row("PC", string.format("%04d   page %d / cell %d", showPC, page, off), C.accent)
		row("CYCLE", tostring(vm.cycles), C.text)
		local nextName = vm.running and decode(vm.mem, vm.pc) or "-"
		row("NEXT", nextName or "-", C.text)
		row("LAST", state.lastOp or "-", C.dim)
	else
		row("PC", "-", C.dim)
		row("CYCLE", "-", C.dim)
		row("NEXT", "-", C.dim)
		row("LAST", "-", C.dim)
	end

	local status, col = vmStatus()
	row("STATE", status, col)

	y = y + 4
	surface.SetDrawColor(C.line2)
	surface.DrawRect(x, y, 298, 1)
	y = y + 10

	draw.SimpleText("OPERAND STACK / 18-TRIT WORDS", "CodeMonoSmall", x, y, C.dim)
	y = y + 20

	if vm and vm.sp > 0 then
		local top = vm.stack[vm.sp]
		drawDigitStrip(x, y, 16, 28, top, T.WORD)
		local dec = T.digitsToInt(top)
		y = y + 34
		draw.SimpleText("T = " .. tostring(dec), "CodeMono", x, y, C.out)
		draw.SimpleText("digits " .. digitString(top), "CodeMonoTiny", x + 96, y + 3, C.dim)
		y = y + 24

		for depth = 2, math.min(vm.sp, 5) do
			local word = vm.stack[vm.sp - depth + 1]
			draw.SimpleText(string.format("#%d", depth), "CodeMonoSmall", x, y, C.dim)
			draw.SimpleText(string.format("%12d", T.digitsToInt(word)), "CodeMonoSmall", x + 26, y, C.text)
			draw.SimpleText(digitString(word), "CodeMonoTiny", x + 142, y + 2, C.dim)
			y = y + 18
		end
	else
		draw.SimpleText("empty", "CodeMono", x, y, C.dim)
		y = y + 24
	end

	y = y + 10
	draw.SimpleText("RETURN STACK", "CodeMonoSmall", x, y, C.dim)
	y = y + 18

	if vm and vm.rsp > 0 then
		for depth = vm.rsp, math.max(vm.rsp - 3, 1), -1 do
			local addr = vm.ret[depth]
			draw.SimpleText(string.format("#%d  %04d  (p%d:%02d)", depth, addr,
				math.floor(addr / T.PAGE_SIZE), addr % T.PAGE_SIZE),
				"CodeMonoSmall", x, y, C.text)
			y = y + 16
		end
	else
		draw.SimpleText("empty", "CodeMonoSmall", x, y, C.dim)
	end
end

local function paintMemory(w, h)
	local vm = state.vm
	local x = 358
	local y = 22

	draw.SimpleText("MEMORY", "CodeTitle", x, y, C.text)
	y = y + 30

	if not vm then
		draw.SimpleText("no machine loaded", "CodeMono", x, y, C.dim)
		return
	end

	local showPC = currentPC(vm)
	local page = math.floor(showPC / T.PAGE_SIZE)
	local off = showPC % T.PAGE_SIZE
	draw.SimpleText(string.format("PAGE %d / 27    PC cell %d", page, off),
		"CodeMonoSmall", x, y, C.dim)
	y = y + 16

	-- 81-cell strip for the hot page
	for i = 0, T.PAGE_SIZE - 1 do
		local v = vm.mem[page * T.PAGE_SIZE + i + 1] or 0
		local col
		if v == 0 then
			col = C.dark
		elseif page == 0 then
			col = C.amber
		elseif cellIsOp(v) then
			col = C.pos
		else
			col = C.accent
		end
		surface.SetDrawColor(col)
		surface.DrawRect(x + i * 4, y, 3, 13)
	end
	surface.SetDrawColor(C.white)
	surface.DrawOutlinedRect(x + off * 4 - 1, y - 2, 5, 17)
	y = y + 24

	-- input cells 1..40
	local n = vm.mem[1] or 0
	draw.SimpleText(string.format("INPUT  n = %d   (cells 1..40, 3 digits each)", n),
		"CodeMonoSmall", x, y, C.dim)
	y = y + 16
	for k = 1, 40 do
		local filled = k <= n
		surface.SetDrawColor(filled and C.amber or C.dark)
		surface.DrawRect(x + (k - 1) * 8, y, 7, 13)
	end
	y = y + 20

	local codes = {}
	for k = 1, math.min(n, 20) do
		codes[#codes + 1] = tostring(vm.mem[1 + k] or 0)
	end
	if n > 20 then codes[#codes + 1] = "..." end
	draw.SimpleText("SYMBOLS  " .. table.concat(codes, " "), "CodeMonoSmall", x, y, C.amber)
	y = y + 24

	-- the named data cells
	local cells = {
		{ 0, "n" },
		{ 42, "i" },
		{ 43, "base" },
		{ 44, "j" },
	}
	for _, cell in ipairs(cells) do
		local addr, name = cell[1], cell[2]
		local value = vm.mem[addr + 1] or 0
		draw.SimpleText(string.format("%02d", addr), "CodeMonoSmall", x, y, C.dim)
		draw.SimpleText(name, "CodeMonoSmall", x + 26, y, C.accent)
		draw.SimpleText(cellString(value), "CodeMonoSmall", x + 66, y, C.text)
		draw.SimpleText(string.format("%6d", value), "CodeMonoSmall", x + 136, y, C.out)
		y = y + 17
	end

	y = y + 6
	draw.SimpleText("CODE WINDOW", "CodeMonoSmall", x, y, C.dim)
	y = y + 18

	local start = math.Clamp(showPC - 2, 0, T.MEM_SIZE - 8)
	for row = 0, 7 do
		local addr = start + row
		local value = vm.mem[addr + 1] or 0
		local name, s = decode(vm.mem, addr)
		if addr > 0 then
			local prev = decode(vm.mem, addr - 1)
			if prev and prev:sub(1, 3) == "LIT" then
				name = ".data " .. tostring(value)
			end
		end

		local isCurrent = (addr == showPC)
		if isCurrent then
			surface.SetDrawColor(Color(24, 48, 33, 255))
			surface.DrawRect(x - 4, y - 3, 362, 21)
		end

		local col = isCurrent and C.white or C.dim
		draw.SimpleText(isCurrent and ">" or " ", "CodeMonoSmall", x, y, C.white)
		draw.SimpleText(string.format("%03d", addr), "CodeMonoSmall", x + 12, y, col)
		drawDigitStrip(x + 44, y, 8, 14, s, 6, "CodeMonoTiny")
		draw.SimpleText(name, "CodeMonoSmall", x + 100, y, C.text)
		y = y + 24
	end
end

local function paintOutput(w, h)
	local x = 752
	local y = 22

	draw.SimpleText("OUTPUT", "CodeTitle", x, y, C.text)
	y = y + 34

	local vm = state.vm
	local text = vm and vm:output() or ""
	if text == "" then
		draw.SimpleText("(nothing emitted yet)", "CodeMonoSmall", x, y, C.dim)
	else
		local lines = wrapText(text, "CodeMonoSmall", 324)
		local first = math.max(1, #lines - 15)
		for i = first, #lines do
			draw.SimpleText(lines[i], "CodeMonoSmall", x, y, C.out)
			y = y + 18
		end
		if state.running and (RealTime() % 1) < 0.5 then
			draw.SimpleText("_", "CodeMonoSmall", x, y, C.pos)
		end
	end

	local by = h - 96
	surface.SetDrawColor(C.line2)
	surface.DrawRect(x, by, 324, 1)
	by = by + 10

	if vm then
		local status = vmStatus()
		draw.SimpleText("STATE  " .. status, "CodeMonoSmall", x, by, C.dim)
		draw.SimpleText(string.format("cycles %d   emitted %d chars", vm.cycles, #text),
			"CodeMonoSmall", x, by + 18, C.dim)
		draw.SimpleText("1 cycle = 1 syllable = 6 digits", "CodeMonoTiny", x, by + 38, C.dim)
		if vm.error then
			draw.SimpleText(vm.error, "CodeMonoTiny", x, by + 54, C.neg)
		end
	else
		draw.SimpleText("no machine", "CodeMonoSmall", x, by, C.neg)
	end
end

-- panel construction --------------------------------------------------------

local function makeButton(parent, text, x, y, w, h, onClick)
	local b = vgui.Create("DButton", parent)
	b:SetPos(x, y)
	b:SetSize(w, h)
	b:SetText("")
	b:SetFont("CodeMono")
	b:SetTextColor(C.text)

	b.Paint = function(self, pw, ph)
		local hover = self:IsHovered()
		surface.SetDrawColor(hover and Color(28, 64, 42) or Color(15, 36, 24))
		surface.DrawRect(0, 0, pw, ph)
		surface.SetDrawColor(hover and C.pos or C.line)
		surface.DrawOutlinedRect(0, 0, pw, ph)
		local label = text
		if self.GetLabelText then label = self:GetLabelText() end
		draw.SimpleText(label, "CodeMono", pw / 2, ph / 2, C.text,
			TEXT_ALIGN_CENTER, TEXT_ALIGN_CENTER)
	end

	b.DoClick = onClick
	return b
end

function CodeLock.OpenVisual(password)
	if IsValid(CodeLock.VisualFrame) then
		CodeLock.VisualFrame:MakePopup()
		if password and password ~= "" then
			CodeLock.VisualFrame:LoadPassword(password)
		end
		return CodeLock.VisualFrame
	end

	frame = vgui.Create("DFrame")
	frame:SetSize(1120, 700)
	frame:Center()
	frame:SetTitle("")
	frame:SetSizable(false)
	frame:SetDraggable(true)
	frame:ShowCloseButton(true)
	frame:MakePopup()

	frame.Paint = function(_, w, h)
		surface.SetDrawColor(C.bg)
		surface.DrawRect(0, 0, w, h)
		surface.SetDrawColor(C.line)
		surface.DrawOutlinedRect(0, 0, w, h)
		draw.SimpleText("CODELOCK // TERNARY MACHINE MONITOR", "CodeTitle", 14, 8, C.text)
		draw.SimpleText("6-digit syllables / 18-digit words / 27x81 memory / RPN",
			"CodeMonoSmall", 14, 30, C.dim)
	end

	display = vgui.Create("DPanel", frame)
	display:SetPos(12, 40)
	display:SetSize(1096, 492)
	display.Paint = function(_, w, h)
		surface.SetDrawColor(C.bg)
		surface.DrawRect(0, 0, w, h)

		drawSection(8, 8, 330, h - 16)
		drawSection(346, 8, 386, h - 16)
		drawSection(740, 8, 348, h - 16)

		paintProcessor(w, h)
		paintMemory(w, h)
		paintOutput(w, h)
	end

	controls = vgui.Create("DPanel", frame)
	controls:SetPos(12, 540)
	controls:SetSize(1096, 148)
	controls.Paint = function(_, w, h)
		surface.SetDrawColor(C.panel)
		surface.DrawRect(0, 0, w, h)
		surface.SetDrawColor(C.line)
		surface.DrawOutlinedRect(0, 0, w, h)

		-- entry well
		surface.SetDrawColor(C.dark)
		surface.DrawRect(13, 17, 302, 32)
		surface.SetDrawColor(C.line2)
		surface.DrawOutlinedRect(13, 17, 302, 32)

		draw.SimpleText("PASSWORD", "CodeMonoTiny", 14, 4, C.dim)

		local status, col = vmStatus()
		draw.SimpleText("STATE  " .. status, "CodeMonoSmall", 760, 14, col)
		if state.vm then
			draw.SimpleText(string.format("PC %04d   CYCLE %d   STACK %d   RETURN %d",
				state.vm.pc, state.vm.cycles, state.vm.sp, state.vm.rsp),
				"CodeMonoTiny", 760, 36, C.dim)
		end

		draw.SimpleText("SPEED", "CodeMonoTiny", 14, 66, C.dim)
		draw.SimpleText(state.speed .. " cps", "CodeMonoSmall", 500, 61, C.text)
		draw.SimpleText("1 syllable = 6 digits", "CodeMonoTiny", 900, 66, C.dim)

		draw.SimpleText("STEP = one syllable   /   RUN = stream at the chosen speed   /   RESET = reload machine",
			"CodeMonoTiny", 14, 100, C.dim)
		draw.SimpleText("the panel drives the same bytecode as codelock_unlock", "CodeMonoTiny", 14, 116, C.dim)
		draw.SimpleText("ROM 365 syllables / encrypted / 3^18 = 387420489 states",
			"CodeMonoTiny", 740, 116, C.dim)
	end

	entry = vgui.Create("DTextEntry", controls)
	entry:SetPos(16, 19)
	entry:SetSize(296, 28)
	entry:SetFont("CodeMono")
	entry:SetTextColor(C.text)
	entry:SetDrawBackground(false)
	entry:SetPlaceholderText("type password (a-z, space)")
	entry:SetValue("")
	entry.OnEnter = function(self)
		loadPassword(self:GetValue())
		setRunning(true)
	end

	makeButton(controls, "LOAD", 322, 18, 80, 30, function()
		loadPassword(entry:GetValue())
	end)
	makeButton(controls, "STEP", 410, 18, 80, 30, function()
		setRunning(false)
		stepOnce()
	end)
	makeButton(controls, "RESET", 608, 18, 84, 30, function()
		loadPassword(entry:GetValue())
	end)

	local runButton = makeButton(controls, "RUN", 498, 18, 102, 30, function()
		if state.vm and not state.vm.running then
			loadPassword(entry:GetValue())
		end
		setRunning(not state.running)
	end)
	runButton.GetLabelText = function()
		return state.running and "PAUSE" or "RUN"
	end

	-- speed slider: logarithmic, so 1..10 cps gets as much room as 100..240
	local S_MIN, S_MAX = 1, 240
	local LOG_MAX = math.log(S_MAX)

	local function speedToFrac(v)
		return math.log(math.Clamp(v, S_MIN, S_MAX)) / LOG_MAX
	end

	local function fracToSpeed(f)
		return math.Clamp(math.floor(math.exp(math.Clamp(f, 0, 1) * LOG_MAX) + 0.5), S_MIN, S_MAX)
	end

	speedSlider = vgui.Create("DPanel", controls)
	speedSlider:SetPos(60, 58)
	speedSlider:SetSize(430, 24)
	pcall(function() speedSlider:SetCursor("sizewe") end)

	local function sliderPick(self)
		local mx = self:ScreenToLocal(gui.MouseX(), gui.MouseY())
		local w = self:GetWide()
		setSpeed(fracToSpeed((mx - 6) / (w - 12)))
	end

	speedSlider.Paint = function(self, w, h)
		local y = math.floor(h / 2)
		surface.SetDrawColor(C.line2)
		surface.DrawRect(6, y - 2, w - 12, 4)

		local px = math.floor(6 + speedToFrac(state.speed) * (w - 12))
		if px > 6 then
			surface.SetDrawColor(C.pos)
			surface.DrawRect(6, y - 2, px - 6, 4)
		end

		for _, v in ipairs({ 1, 10, 40, 120, 240 }) do
			local tx = math.floor(6 + speedToFrac(v) * (w - 12))
			surface.SetDrawColor(C.line)
			surface.DrawRect(tx, y - 6, 1, 12)
		end

		surface.SetDrawColor(C.text)
		surface.DrawRect(px - 1, y - 8, 3, 16)
		surface.DrawOutlinedRect(px - 4, y - 9, 9, 18)
	end

	speedSlider.OnMousePressed = function(self, mc)
		if mc ~= MOUSE_LEFT then return end
		self.dragging = true
		sliderPick(self)
	end

	speedSlider.OnMouseReleased = function(self)
		self.dragging = false
	end

	speedSlider.Think = function(self)
		if not self.dragging then return end
		if not input.IsMouseDown(MOUSE_LEFT) then
			self.dragging = false
			return
		end
		sliderPick(self)
	end

	makeButton(controls, "1", 570, 58, 42, 24, function()
		setSpeed(1)
	end)
	makeButton(controls, "10", 618, 58, 46, 24, function()
		setSpeed(10)
	end)
	makeButton(controls, "40", 670, 58, 46, 24, function()
		setSpeed(40)
	end)
	makeButton(controls, "120", 722, 58, 52, 24, function()
		setSpeed(120)
	end)
	makeButton(controls, "MAX", 780, 58, 60, 24, function()
		setSpeed(240)
	end)

	frame.Think = function(self)
		if not self:IsVisible() then return end
		if not state.running or not state.vm then return end
		if not state.vm.running then
			state.running = false
			return
		end

		-- Panel:Think() gets no delta, so ask the engine.  Clamp it: a long
		-- loading hitch must not dump thousands of syllables in one frame.
		local dt = math.min(FrameTime(), 0.1)
		state.credit = math.min(state.credit + dt * state.speed, 8)
		local steps = 0
		while state.credit >= 1 and steps < 64 do
			if not stepOnce() then break end
			state.credit = state.credit - 1
			steps = steps + 1
		end
	end

	frame.OnRemove = function()
		state.running = false
		CodeLock.VisualFrame = nil
	end

	function frame:LoadPassword(password)
		loadPassword(password)
	end

	function frame:SetSpeed(cps)
		setSpeed(cps)
	end

	function frame:Start()
		setRunning(true)
	end

	function frame:Stop()
		setRunning(false)
	end

	function frame:StepOnce()
		return stepOnce()
	end

	CodeLock.VisualFrame = frame
	CodeLock.Visual = {
		frame = frame,
		state = state,
		load = loadPassword,
		step = stepOnce,
		setSpeed = setSpeed,
		setRunning = setRunning,
	}

	loadPassword(password or "")
	return frame
end

concommand.Add("codelock_visual", function(_, _, args)
	local password = table.concat(args, " ")
	CodeLock.OpenVisual(password)
	if password ~= "" then
		MsgN("[CODELOCK] monitor loaded with a new input.")
	end
end, nil, "Open the step-by-step machine monitor.")

concommand.Add("codelock_slow", function(_, _, args)
	local list = {}
	for i = 1, #args do list[i] = args[i] end

	local cps = 2
	if #list > 1 and tonumber(list[#list]) then
		cps = math.Clamp(tonumber(list[#list]), 1, 240)
		table.remove(list)
	end

	local password = table.concat(list, " ")
	local f = CodeLock.OpenVisual(password)
	f:SetSpeed(cps)
	f:Start()

	MsgN(string.format("[CODELOCK] slow monitor: %d cycles/sec (codelock_slow <password> <cps>)", cps))
end, nil, "Open the monitor, load a password and run it slowly.")

MsgN("[CODELOCK] visual monitor ready. Type codelock_visual or codelock_slow <password> [cps].")
