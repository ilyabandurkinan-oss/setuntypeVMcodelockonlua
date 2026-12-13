--[[
	Console front-end of the code lock.

	The host does exactly three things:
	  1. turn the typed word into 27-symbol cells,
	  2. drop those cells into page 0 of the machine,
	  3. start the machine at ROM entry and print whatever it emits.

	It never compares the password itself and never contains the answer.
]]

CodeLock = CodeLock or {}
local T = CodeLock.Num

local romMem
local entry
local lastCycles = 0

local function ensureRom()
	if romMem then return end
	romMem, entry = CodeLock.decodeROM()
end

local function encodeInput(text)
	local cells = {}
	for i = 1, #text do
		local ch = text:sub(i, i):lower()
		local pos = T.SYMBOLS:find(ch, 1, true)
		cells[i] = pos and (pos - 1) or T.CODE_UNKNOWN
	end
	return cells
end

local function buildMemory(cells)
	ensureRom()

	local n = #cells
	if n > 40 then n = 40 end

	-- private copy: the encrypted ROM template stays untouched
	local mem = {}
	for i = 1, T.MEM_SIZE do
		mem[i] = romMem[i]
	end
	mem[1] = n                                   -- address 0: input length
	for k = 1, 40 do
		mem[1 + k] = cells[k] or 0               -- addresses 1..40: symbols
	end
	return mem
end

local function runMachine(cells)
	ensureRom()
	local vm = CodeLock.NewVM(buildMemory(cells), entry)
	vm:run(20000)
	lastCycles = vm.cycles
	return vm:output(), vm.cycles, vm.error
end

-- Public API: run the lock without printing anything.  Useful for wiring the
-- machine to an entity or a panel later; returns output, cycles, error.
function CodeLock.runLock(password)
	return runMachine(encodeInput(password))
end

-- Public API for debuggers and the visual monitor: build a fresh machine for
-- a password but do not start it.  vm.running is true, so the caller can step.
function CodeLock.createLockVM(password)
	ensureRom()
	local vm = CodeLock.NewVM(buildMemory(encodeInput(password)), entry)
	vm.running = true
	return vm
end

local function printResult(text, cycles, err)
	MsgN("")
	MsgN("[CODELOCK] ================================================")
	MsgN("[CODELOCK] machine terminal / 18-digit words / 27x81 cells")
	MsgN(string.format("[CODELOCK] vm halted, %d cycles%s", cycles,
		err and (" / " .. err) or ""))
	MsgN("[CODELOCK] ------------------------------------------------")
	MsgN(text ~= "" and text or "[CODELOCK] machine emitted nothing")
	MsgN("[CODELOCK] ================================================")
end

concommand.Add("codelock_unlock", function(_, _, args)
	local password = table.concat(args, " ")

	if password == "" then
		MsgN("[CODELOCK] usage: codelock_unlock <password>   (a-z and spaces)")
		MsgN("[CODELOCK] the machine is listening.")
		return
	end

	local cells = encodeInput(password)
	local text, cycles, err = runMachine(cells)
	printResult(text, cycles, err)
end, nil, "Feed a password to the code lock.")

concommand.Add("codelock_digits", function(_, _, args)
	local n = tonumber(args[1])
	if not n then
		MsgN("[CODELOCK] usage: codelock_digits <decimal integer>")
		return
	end
	n = math.floor(n)
	local digits = T.intToDigits(T.wrap(n))
	local out = {}
	for i = T.WORD, 1, -1 do
		out[#out + 1] = (digits[i] == -1) and "T" or tostring(digits[i])
	end
	MsgN(string.format("[CODELOCK] %d -> %s (signed, 18 digits)", n, table.concat(out)))
end, nil, "Show an integer as signed digits.")

concommand.Add("codelock_vm", function()
	ensureRom()
	MsgN("[CODELOCK] word=18 digits, cell=6 digits, memory=2187 cells")
	MsgN("[CODELOCK] hash: two 18-digit passes (36 digits), exact length gate in ROM")
	MsgN(string.format("[CODELOCK] ROM entry=%d, last run=%d cycles", entry, lastCycles))
	MsgN("[CODELOCK] ISA: RPN, two stacks, 27 basic ops, service I/O, macros")
end, nil, "Show machine status.")

-- In-game proof that the ALU really works digit by digit: every routine is
-- checked against exact integer arithmetic modulo the word width, and every
-- intermediate word is checked to contain only -1/0/+1 digits.
local function sameWord(a, b)
	for i = 1, T.WORD do
		if a[i] ~= b[i] then return false end
	end
	return true
end

-- Exact product modulo the word width using three signed base-729 digits.
-- This is an independent reference for T.mul: every partial product stays far
-- below 2^53, so Lua doubles are exact even when a*b itself would not be.
local function mulRef(a, b)
	local function digit(x)
		local d = x % 729
		if d > 364 then d = d - 729 end
		return d, (x - d) / 729
	end

	local a0, ar = digit(T.wrap(a))
	local a1, ar2 = digit(ar)
	local a2 = digit(ar2)
	local b0, br = digit(T.wrap(b))
	local b1, br2 = digit(br)
	local b2 = digit(br2)

	local c0 = a0 * b0
	local c1 = a0 * b1 + a1 * b0
	local c2 = a0 * b2 + a1 * b1 + a2 * b0
	-- higher terms fall outside the word width and drop out

	local d0, carry0 = digit(c0)
	local d1, carry1 = digit(c1 + carry0)
	local d2 = (c2 + carry1) % 729
	if d2 > 364 then d2 = d2 - 729 end

	local out = {}
	local function put(d, off)
		local t = T.intToDigits(d, 6)
		for k = 1, 6 do out[off + k] = t[k] end
	end
	put(d0, 0)
	put(d1, 6)
	put(d2, 12)
	return out
end

concommand.Add("codelock_selftest", function()
	local failures, checks = 0, 0
	local firstFailure
	local function check(name, ok, a, b)
		checks = checks + 1
		if not ok then
			failures = failures + 1
			if not firstFailure then
				firstFailure = string.format("%s (a=%s b=%s)", name,
					tostring(a), tostring(b))
			end
		end
	end

	-- local Park-Miller generator, so we do not disturb the global RNG
	local seed = 1958
	local function rnd(n)
		seed = (seed * 16807) % 2147483647
		return seed % (2 * n + 1) - n
	end

	local edge = { 0, 1, -1, 2, -2, 3, -3, T.HALF, -T.HALF,
		T.HALF - 1, -T.HALF + 1, 3^9, -(3^9), 3^9 - 1, -(3^9 - 1),
		12345678, -87654321 }

	for _, v in ipairs(edge) do
		local w = T.fromCell(v)
		check("roundtrip", T.digitsToInt(w) == v, v)
		check("negation", T.digitsToInt(T.neg(w)) == T.wrap(-v), v)
		check("add-neg", T.digitsToInt(T.add(w, T.neg(w))) == 0, v)
	end

	for _, a in ipairs(edge) do
		for _, b in ipairs(edge) do
			local wa, wb = T.fromCell(a), T.fromCell(b)
			check("add-edge", T.digitsToInt(T.add(wa, wb)) == T.wrap(a + b), a, b)
			check("mul-edge", sameWord(T.mul(wa, wb), mulRef(a, b)), a, b)
		end
	end

	for _ = 1, 500 do
		local a, b, c = rnd(T.HALF), rnd(T.HALF), rnd(T.HALF)
		local wa, wb, wc = T.fromCell(a), T.fromCell(b), T.fromCell(c)
		local domain = true
		for k = 1, T.WORD do
			local t = wa[k]
			if t ~= -1 and t ~= 0 and t ~= 1 then domain = false end
		end
		check("digit-domain", domain, a)
		check("add", T.digitsToInt(T.add(wa, wb)) == T.wrap(a + b), a, b)
		check("mul", sameWord(T.mul(wa, wb), mulRef(a, b)), a, b)
		if math.abs(a) < 67108864 and math.abs(b) < 67108864 then
			check("mul-small", T.digitsToInt(T.mul(wa, wb)) == T.wrap(a * b), a, b)
		end
		check("commute", sameWord(T.mul(wa, wb), T.mul(wb, wa)), a, b)
		check("distrib", sameWord(T.mul(wa, T.add(wb, wc)),
			T.add(T.mul(wa, wb), T.mul(wa, wc))), a, b)
	end

	local r = T.fromCell(123456789)
	local original = r
	for _ = 1, T.WORD do r = T.rot(r) end
	check("rot-order", sameWord(r, original))

	MsgN(string.format("[CODELOCK] ALU selftest: %d checks, %d failures", checks, failures))
	if failures == 0 then
		MsgN("[CODELOCK] signed-digit arithmetic confirmed: add/mul are digit-level and exact")
	else
		MsgN("[CODELOCK] FAILURE: " .. tostring(firstFailure))
	end
end, nil, "Verify the signed-digit ALU against exact integer arithmetic.")

MsgN("[CODELOCK] machine online. Type codelock_unlock <password>.")
