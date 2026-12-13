--[[
	ROM loader for the lock.

	The image is stored as a gamma-encrypted digit stream packed five digits
	to a byte and written out as hex.  The key is a Park-Miller LCG reduced
	mod 3.  Decoding happens once, at load; after that the machine sees plain
	syllables.

	The ciphertext contains the program *and* both answer strings, so the
	Lua side has no idea what the right answer is.
]]

CodeLock = CodeLock or {}
local T = CodeLock.Num

local KEY_SEED = 1958

function CodeLock.decodeROM()
	local data = CodeLock.ROM
	local hex = data.hex

	-- hex -> cipher digits (five per byte, most significant first)
	local cipher = {}
	local count = 0
	for i = 1, #hex, 2 do
		local byte = tonumber(hex:sub(i, i + 1), 16) or 0
		local digits = {}
		for k = 5, 1, -1 do
			digits[k] = byte % 3
			byte = (byte - digits[k]) / 3
		end
		for k = 1, 5 do
			count = count + 1
			cipher[count] = digits[k] - 1
		end
	end

	if count ~= data.length * 6 then
		error(string.format("CodeLock ROM: expected %d digits, got %d",
			data.length * 6, count))
	end

	-- gamma-decrypt and repack six digits into one syllable
	local seed = KEY_SEED
	local mem = {}
	for s = 1, data.length do
		local base = (s - 1) * 6
		local value = 0
		local power = 1
		for k = 1, 6 do
			seed = (seed * 16807) % 2147483647
			local key = seed % 3 - 1
			local digit = (cipher[base + k] - key + 1) % 3 - 1
			value = value + digit * power
			power = power * 3
		end
		mem[s] = value
	end

	return mem, data.entry
end
