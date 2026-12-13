--[[
	Signed-digit primitives.

	Digits are -1, 0, +1.  A syllable is 6 digits, a stack word is
	18 digits.  All arithmetic below is done digit by digit, like the real
	machine: ripple-carry addition, signed schoolbook multiplication and
	a cyclic digit rotation.  No decimal shortcuts in the ALU.
]]

CodeLock = CodeLock or {}
local T = {}
CodeLock.Num = T

local floor = math.floor

T.WORD      = 18
T.POW3      = 387420489          -- word modulus
T.HALF      = 193710244          -- half of the word range
T.PAGE_SIZE = 81                 -- cells per page
T.NUM_PAGES = 27                 -- pages
T.MEM_SIZE  = 2187               -- 27 * 81
T.CODE_UNKNOWN = 27              -- password symbol outside the alphabet
T.SYMBOLS   = "abcdefghijklmnopqrstuvwxyz "

-- little-endian digit array -> signed integer
function T.digitsToInt(t, from, to)
	from = from or 1
	to = to or #t
	local v = 0
	for i = to, from, -1 do
		v = v * 3 + t[i]
	end
	return v
end

-- signed integer -> little-endian digit array of w digits
function T.intToDigits(n, w)
	w = w or T.WORD
	local out = {}
	for i = 1, w do
		local r = n % 3
		if r == 2 then r = -1 end
		out[i] = r
		n = (n - r) / 3
	end
	return out
end

-- fold an integer into the signed 18-digit ring
function T.wrap(n)
	return (n + T.HALF) % T.POW3 - T.HALF
end

function T.zero()
	local out = {}
	for i = 1, T.WORD do out[i] = 0 end
	return out
end

function T.neg(a)
	local out = {}
	for i = 1, T.WORD do out[i] = -a[i] end
	return out
end

function T.sign(a)
	for i = T.WORD, 1, -1 do
		if a[i] ~= 0 then return a[i] end
	end
	return 0
end

function T.add(a, b)
	local out = {}
	local carry = 0
	for i = 1, T.WORD do
		local s = a[i] + b[i] + carry
		if s > 1 then
			out[i] = s - 3
			carry = 1
		elseif s < -1 then
			out[i] = s + 3
			carry = -1
		else
			out[i] = s
			carry = 0
		end
	end
	return out
end

-- a << k digits, truncated at the word width
function T.shift(a, k)
	local out = {}
	for i = 1, T.WORD do out[i] = 0 end
	for i = 1, T.WORD - k do
		out[i + k] = a[i]
	end
	return out
end

function T.mul(a, b)
	-- Signed schoolbook multiplication.  Every non-zero digit of b produces
	-- a shifted copy of |a|: +1 adds it, -1 subtracts it.  The old loop only
	-- handled +1, silently dropping every -1 digit of the multiplier, so it
	-- did not compute a true square.  Carries ripple inside the 18-digit
	-- word; the carry out of the top is dropped (arithmetic modulo the
	-- word width).
	local negative = false
	if T.sign(a) < 0 then a = T.neg(a); negative = not negative end
	if T.sign(b) < 0 then b = T.neg(b); negative = not negative end

	local res = T.zero()
	local W = T.WORD
	for i = 1, W do
		local t = b[i]
		if t ~= 0 then
			local carry = 0
			for j = i, W do
				local s = res[j] + t * a[j - i + 1] + carry
				if s > 1 then
					res[j] = s - 3
					carry = 1
				elseif s < -1 then
					res[j] = s + 3
					carry = -1
				else
					res[j] = s
					carry = 0
				end
			end
		end
	end
	if negative then res = T.neg(res) end
	return res
end

-- rotate the 18-digit word one digit left, wrapping the top digit down
function T.rot(a)
	local out = {}
	out[1] = a[T.WORD]
	for i = 2, T.WORD do
		out[i] = a[i - 1]
	end
	return out
end

function T.fromCell(v)
	return T.intToDigits(T.wrap(v))
end
