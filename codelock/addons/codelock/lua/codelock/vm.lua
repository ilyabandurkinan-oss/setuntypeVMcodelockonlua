--[[
	Stack virtual machine (RPN, two stacks).

	Memory: 27 pages x 81 six-digit syllables, linear addresses 0..2186.
	Stack words: 18 digits.  Program counter is a linear address.

	Instruction encoding:
	  operation syllable:  0 0 type opcode[3 digits]
	    type  0 = basic, 1 = service, -1 = macro
	  address syllable:    length page_reg offset[4 digits]

	The Lua host never sees the combination rule for the lock: it just
	fills the input cells, starts the machine and prints what the machine
	emits.  Everything else is bytecode in ROM.
]]

CodeLock = CodeLock or {}
local T = CodeLock.Num

local VM = {}
VM.__index = VM

function CodeLock.NewVM(mem, pc)
	local self = setmetatable({}, VM)
	self.mem = mem or {}
	self.pc = pc or 0
	self.sp = 0
	self.stack = {}
	self.rsp = 0
	self.ret = {}
	self.running = false
	self.cycles = 0
	self.out = {}
	self.outLen = 0
	self.error = nil
	self.pageRegs = { [-1] = 0, [0] = 1, [1] = 2 }
	return self
end

-- stack ---------------------------------------------------------------------

function VM:push(w)
	self.sp = self.sp + 1
	self.stack[self.sp] = w
end

function VM:pop()
	if self.sp == 0 then
		self.error = "operand stack underflow"
		self.running = false
		return T.zero()
	end
	local w = self.stack[self.sp]
	self.stack[self.sp] = nil
	self.sp = self.sp - 1
	return w
end

function VM:peek()
	if self.sp == 0 then return T.zero() end
	return self.stack[self.sp]
end

function VM:pushReturn(addr)
	self.rsp = self.rsp + 1
	self.ret[self.rsp] = addr
end

function VM:popReturn()
	if self.rsp == 0 then
		self.error = "return stack underflow"
		self.running = false
		return 0
	end
	local a = self.ret[self.rsp]
	self.ret[self.rsp] = nil
	self.rsp = self.rsp - 1
	return a
end

-- memory --------------------------------------------------------------------

function VM:read(addr)
	if addr < 0 or addr >= T.MEM_SIZE then
		self.error = "memory read out of range: " .. tostring(addr)
		self.running = false
		return 0
	end
	return self.mem[addr + 1] or 0
end

function VM:write(addr, value)
	if addr < 0 or addr >= T.MEM_SIZE then
		self.error = "memory write out of range: " .. tostring(addr)
		self.running = false
		return
	end
	self.mem[addr + 1] = T.wrap(value)
end

-- execution -----------------------------------------------------------------

function VM:run(maxCycles)
	maxCycles = maxCycles or 20000
	self.running = true
	while self.running do
		if self.cycles >= maxCycles then
			self.error = "cycle limit exceeded"
			self.running = false
			break
		end
		self:step()
	end
	return self.error == nil
end

function VM:step()
	local syl = T.intToDigits(self:read(self.pc), 6)
	self.pc = self.pc + 1
	self.cycles = self.cycles + 1

	if syl[1] == 0 and syl[2] == 0 then
		local opcode = syl[4] + 3 * syl[5] + 9 * syl[6]
		local opType = syl[3]
		if opType == 0 then
			self:execBasic(opcode)
		elseif opType == 1 then
			self:execService(opcode)
		elseif opType == -1 then
			self:execMacro(opcode)
		else
			self.error = "bad operation type " .. tostring(opType)
			self.running = false
		end
	else
		self:execAddress(syl)
	end
end

function VM:execAddress(syl)
	local page = self.pageRegs[syl[2]] or 0
	local off = syl[3] + 3 * syl[4] + 9 * syl[5] + 27 * syl[6]
	self:push(T.fromCell(self:read(page * T.PAGE_SIZE + off)))
end

function VM:execBasic(op)
	if op == 0 then
		-- NOP
	elseif op == 1 then
		local b, a = self:pop(), self:pop()
		self:push(T.add(a, b))
	elseif op == 2 then
		local b, a = self:pop(), self:pop()
		self:push(T.add(a, T.neg(b)))
	elseif op == 3 then
		local b, a = self:pop(), self:pop()
		self:push(T.mul(a, b))
	elseif op == 4 then
		local b, a = self:pop(), self:pop()
		local bi = T.digitsToInt(b)
		if bi == 0 then
			self.error = "division by zero"
			self.running = false
		else
			local q = T.digitsToInt(a) / bi
			if q >= 0 then q = math.floor(q) else q = math.ceil(q) end
			self:push(T.fromCell(q))
		end
	elseif op == 5 then
		self:push(self:peek())
	elseif op == 6 then
		self:pop()
	elseif op == 7 then
		if self.sp >= 2 then
			self.stack[self.sp], self.stack[self.sp - 1] =
				self.stack[self.sp - 1], self.stack[self.sp]
		end
	elseif op == 8 then
		local b = T.digitsToInt(self:pop())
		local a = T.digitsToInt(self:pop())
		local c = 0
		if a < b then c = -1 elseif a > b then c = 1 end
		self:push(T.fromCell(c))
	elseif op == 9 then
		self.pc = T.digitsToInt(self:pop())
	elseif op == 10 or op == 11 or op == 12 then
		local target = T.digitsToInt(self:pop())
		local cond = T.digitsToInt(self:pop())
		local take = (op == 10 and cond == 0)
			or (op == 11 and cond < 0)
			or (op == 12 and cond > 0)
		if take then self.pc = target end
	elseif op == 13 then
		local target = T.digitsToInt(self:pop())
		self:pushReturn(self.pc)
		self.pc = target
	elseif op == -1 then
		self:push(T.neg(self:pop()))
	elseif op == -2 then
		local a = self:pop()
		if T.sign(a) < 0 then a = T.neg(a) end
		self:push(a)
	elseif op == -3 then
		if self.sp >= 2 then
			self:push(self.stack[self.sp - 1])
		end
	elseif op == -4 then
		if self.sp >= 3 then
			local a = self.stack[self.sp - 2]
			local b = self.stack[self.sp - 1]
			local c = self.stack[self.sp]
			self.stack[self.sp - 2] = b
			self.stack[self.sp - 1] = c
			self.stack[self.sp] = a
		end
	elseif op == -5 then
		local addr = T.digitsToInt(self:pop())
		local value = T.digitsToInt(self:pop())
		self:write(addr, value)
	elseif op == -6 then
		local addr = T.digitsToInt(self:pop())
		self:push(T.fromCell(self:read(addr)))
	elseif op == -7 then
		self.pc = self:popReturn()
	elseif op == -8 then
		self.running = false
	else
		self.error = "bad basic opcode " .. tostring(op)
		self.running = false
	end
end

function VM:execService(op)
	if op == 0 then
		-- LIT: the following syllable is a literal
		self:push(T.fromCell(self:read(self.pc)))
		self.pc = self.pc + 1
	elseif op == 1 then
		self.outLen = self.outLen + 1
		self.out[self.outLen] = tostring(T.digitsToInt(self:pop()))
	elseif op == 2 then
		self:push(T.zero())
	elseif op == 3 then
		-- EMIT: low byte of the popped word becomes a character
		local v = T.digitsToInt(self:pop())
		if v >= 0 and v <= 255 then
			self.outLen = self.outLen + 1
			self.out[self.outLen] = string.char(v)
		end
	else
		self.error = "bad service opcode " .. tostring(op)
		self.running = false
	end
end

function VM:execMacro(op)
	if op == 0 then
		self:push(T.rot(self:pop()))
	elseif op == 1 then
		local a = self:pop()
		self:push(T.mul(a, a))
	elseif op == 2 then
		local a = self:pop()
		self:push(T.add(T.rot(a), T.mul(a, a)))
	else
		self.error = "bad macro opcode " .. tostring(op)
		self.running = false
	end
end

function VM:output()
	return table.concat(self.out)
end

return VM
