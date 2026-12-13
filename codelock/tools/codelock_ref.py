#!/usr/bin/env python3
"""
Signed-digit machine: reference model + assembler + lock ROM generator.

This is the *build-time* half of the GMod addon.  It assembles a small
RPN program for the virtual machine, checks that the password hash lands
on the expected 18-digit target, runs collision tests, and emits the
encrypted ROM blob consumed by lua/codelock/rom.lua.

Machine summary (matches lua/codelock/vm.lua):
  * digits -1, 0, +1
  * syllable = 6 digits
  * word      = 18 digits
  * memory    = 27 pages x 81 syllables (linear addresses 0..2186)
  * two stacks: operand stack (18-digit words) and return stack
  * ISA: see OP_*/MAC_* below
"""

from __future__ import annotations

import random
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple

W = 18                     # digits per stack word
POW3 = 3 ** W              # 387_420_489
HALF = (POW3 - 1) // 2     # 193_710_244
PAGE_SIZE = 81
NUM_PAGES = 27
MEM_SIZE = NUM_PAGES * PAGE_SIZE

# ---------------------------------------------------------------------------
# signed-digit arithmetic
# ---------------------------------------------------------------------------


def int_to_digits(n: int, width: int = W) -> List[int]:
    out = []
    for _ in range(width):
        r = n % 3
        if r == 2:
            r = -1
        out.append(r)
        n = (n - r) // 3
    return out


def digits_to_int(t: List[int]) -> int:
    v = 0
    for digit in reversed(t):
        v = v * 3 + digit
    return v


def wrap(n: int) -> int:
    return (n + HALF) % POW3 - HALF


def digit_add(a: List[int], b: List[int], w: int = W) -> List[int]:
    out = [0] * w
    carry = 0
    for i in range(w):
        s = a[i] + b[i] + carry
        if s > 1:
            out[i] = s - 3
            carry = 1
        elif s < -1:
            out[i] = s + 3
            carry = -1
        else:
            out[i] = s
            carry = 0
    return out


def digit_neg(a: List[int]) -> List[int]:
    return [-t for t in a]


def digit_shift(a: List[int], k: int, w: int = W) -> List[int]:
    if k >= w:
        return [0] * w
    return [0] * k + a[: w - k]


def digit_sign(a: List[int]) -> int:
    for i in range(len(a) - 1, -1, -1):
        if a[i] != 0:
            return a[i]
    return 0


def digit_mul(a: List[int], b: List[int], w: int = W) -> List[int]:
    """Signed schoolbook multiplication in signed-digit form.

    Every non-zero digit of the multiplier contributes a shifted copy of the
    multiplicand: +1 adds it, -1 subtracts it.  Carries ripple inside the
    word; the carry out of the top digit is dropped, which is exactly
    multiplication in the ring Z/3^w.  This is the *correct* version: the
    previous loop silently ignored -1 digits in the multiplier, so it did
    not compute a square at all.
    """
    neg = False
    if digit_sign(a) < 0:
        a = digit_neg(a)
        neg = not neg
    if digit_sign(b) < 0:
        b = digit_neg(b)
        neg = not neg
    res = [0] * w
    for i, t in enumerate(b):
        if t == 0:
            continue
        carry = 0
        for j in range(i, w):
            s = res[j] + t * a[j - i] + carry
            if s > 1:
                res[j] = s - 3
                carry = 1
            elif s < -1:
                res[j] = s + 3
                carry = -1
            else:
                res[j] = s
                carry = 0
    if neg:
        res = digit_neg(res)
    return res


def digit_rot(a: List[int]) -> List[int]:
    """Rotate the 18-digit word one digit to the left (wrapping)."""
    return [a[-1]] + a[:-1]


def word(n: int) -> List[int]:
    return int_to_digits(wrap(n))


# ---------------------------------------------------------------------------
# ISA
# ---------------------------------------------------------------------------

# basic operations, type = 0
OP_NOP, OP_ADD, OP_SUB, OP_MUL, OP_DIV = 0, 1, 2, 3, 4
OP_DUP, OP_DROP, OP_SWAP, OP_CMP = 5, 6, 7, 8
OP_JMP, OP_JZ, OP_JN, OP_JP, OP_CALL = 9, 10, 11, 12, 13
OP_NEG, OP_ABS, OP_OVER, OP_ROT, OP_STORE, OP_FETCH = -1, -2, -3, -4, -5, -6
OP_RET, OP_HALT = -7, -8

# service operations, type = 1
SV_LIT, SV_OUT, SV_IN, SV_EMIT = 0, 1, 2, 3

# macro operations, type = -1
MAC_ROT, MAC_SQR, MAC_MIX = 0, 1, 2

BASIC = {
    "nop": OP_NOP, "add": OP_ADD, "sub": OP_SUB, "mul": OP_MUL, "div": OP_DIV,
    "dup": OP_DUP, "drop": OP_DROP, "swap": OP_SWAP, "cmp": OP_CMP,
    "jmp": OP_JMP, "jz": OP_JZ, "jn": OP_JN, "jp": OP_JP, "call": OP_CALL,
    "neg": OP_NEG, "abs": OP_ABS, "over": OP_OVER, "rot": OP_ROT,
    "store": OP_STORE, "fetch": OP_FETCH, "ret": OP_RET, "halt": OP_HALT,
}


def cell_op(op_type: int, opcode: int) -> List[int]:
    return [0, 0, op_type] + int_to_digits(opcode, 3)


def cell_int(v: int) -> List[int]:
    assert -364 <= v <= 364, v
    return int_to_digits(v, 6)


class Assembler:
    """Two-pass RPN assembler.  LIT/address operands may be labels."""

    def __init__(self):
        self.items: List[Tuple[str, Optional[str]]] = []
        self.labels: Dict[str, int] = {}

    def add(self, mnemonic: str, arg=None):
        self.items.append((mnemonic, arg))

    def label(self, name: str):
        self.items.append((":label:", name))

    def _size(self, mnemonic: str, arg) -> int:
        if mnemonic == "lit":
            return 2
        if mnemonic in ("jmp", "jz", "jn", "jp", "call"):
            return 3 if arg is not None else 1
        return 1

    def assemble(self, origin: int = 0) -> List[int]:
        # pass 1: addresses
        addr = origin
        for mnem, arg in self.items:
            if mnem == ":label:":
                self.labels[arg] = addr
            else:
                addr += self._size(mnem, arg)
        # pass 2: emit syllables
        out: List[int] = []
        for mnem, arg in self.items:
            if mnem == ":label:":
                continue
            if mnem == "lit":
                out.append(digits_to_int(cell_op(1, SV_LIT)))
                v = self.labels.get(arg, arg) if isinstance(arg, str) else arg
                out.append(digits_to_int(cell_int(v)))
            elif mnem in ("jmp", "jz", "jn", "jp", "call"):
                if arg is not None:
                    target = self.labels.get(arg, arg)
                    out.append(digits_to_int(cell_op(1, SV_LIT)))
                    out.append(digits_to_int(cell_int(target)))
                out.append(digits_to_int(cell_op(0, BASIC[mnem])))
            elif mnem == "rot":
                out.append(digits_to_int(cell_op(-1, MAC_ROT)))
            elif mnem == "sqr":
                out.append(digits_to_int(cell_op(-1, MAC_SQR)))
            elif mnem == "emit":
                out.append(digits_to_int(cell_op(1, SV_EMIT)))
            else:
                out.append(digits_to_int(cell_op(0, BASIC[mnem])))
        return out


# ---------------------------------------------------------------------------
# VM
# ---------------------------------------------------------------------------


class VM:
    def __init__(self, mem: Optional[List[int]] = None, pc: int = 0):
        self.mem = list(mem) if mem else [0] * MEM_SIZE
        self.pc = pc
        self.stack: List[List[int]] = []
        self.ret: List[int] = []
        self.running = False
        self.cycles = 0
        self.out: List[str] = []
        self.error: Optional[str] = None
        self.page_regs = {-1: 0, 0: 1, 1: 2}

    # stack helpers ---------------------------------------------------------
    def push(self, v: List[int]):
        self.stack.append(v)

    def pop(self) -> List[int]:
        if not self.stack:
            self.error = "operand stack underflow"
            self.running = False
            return word(0)
        return self.stack.pop()

    # memory ---------------------------------------------------------------
    def read(self, addr: int) -> int:
        if 0 <= addr < MEM_SIZE:
            return self.mem[addr]
        self.error = f"memory read out of range: {addr}"
        self.running = False
        return 0

    def write(self, addr: int, val: int):
        if 0 <= addr < MEM_SIZE:
            self.mem[addr] = wrap(val)
        else:
            self.error = f"memory write out of range: {addr}"
            self.running = False

    # execution ------------------------------------------------------------
    def run(self, max_cycles: int = 20000) -> bool:
        self.running = True
        while self.running and self.cycles < max_cycles:
            self.step()
        if self.running:
            self.error = "cycle limit"
            self.running = False
        return self.error is None

    def step(self):
        syl = int_to_digits(self.read(self.pc), 6)
        self.pc += 1
        self.cycles += 1
        if syl[0] == 0 and syl[1] == 0:
            self.exec_op(syl[2], digits_to_int(syl[3:6]))
        else:
            self.exec_addr(syl)

    def exec_addr(self, syl: List[int]):
        # address syllable: t0 = length, t1 = page register, t2..t5 = offset
        page = self.page_regs.get(syl[1], 0)
        off = digits_to_int([syl[2], syl[3], syl[4], syl[5]])
        self.push(word(self.read(page * PAGE_SIZE + off)))

    def exec_op(self, op_type: int, opcode: int):
        if op_type == 0:
            self.exec_basic(opcode)
        elif op_type == 1:
            self.exec_service(opcode)
        elif op_type == -1:
            self.exec_macro(opcode)
        else:
            self.error = f"bad operation type {op_type}"
            self.running = False

    def exec_basic(self, op: int):
        if op == OP_NOP:
            pass
        elif op == OP_ADD:
            b, a = self.pop(), self.pop()
            self.push(digit_add(a, b))
        elif op == OP_SUB:
            b, a = self.pop(), self.pop()
            self.push(digit_add(a, digit_neg(b)))
        elif op == OP_MUL:
            b, a = self.pop(), self.pop()
            self.push(digit_mul(a, b))
        elif op == OP_DIV:
            b, a = self.pop(), self.pop()
            bi = digits_to_int(b)
            if bi == 0:
                self.error = "division by zero"
                self.running = False
            else:
                # Lua truncates toward zero, so the reference model must too.
                ai = digits_to_int(a)
                q = abs(ai) // abs(bi)
                if (ai < 0) != (bi < 0):
                    q = -q
                self.push(word(q))
        elif op == OP_DUP:
            self.push(self.stack[-1] if self.stack else word(0))
        elif op == OP_DROP:
            self.pop()
        elif op == OP_SWAP:
            if len(self.stack) >= 2:
                self.stack[-1], self.stack[-2] = self.stack[-2], self.stack[-1]
        elif op == OP_CMP:
            b, a = digits_to_int(self.pop()), digits_to_int(self.pop())
            self.push(word(-1 if a < b else (1 if a > b else 0)))
        elif op == OP_JMP:
            self.pc = digits_to_int(self.pop())
        elif op in (OP_JZ, OP_JN, OP_JP):
            target = digits_to_int(self.pop())
            cond = digits_to_int(self.pop())
            take = (op == OP_JZ and cond == 0) or (op == OP_JN and cond < 0) or (op == OP_JP and cond > 0)
            if take:
                self.pc = target
        elif op == OP_CALL:
            target = digits_to_int(self.pop())
            self.ret.append(self.pc)
            self.pc = target
        elif op == OP_NEG:
            self.push(digit_neg(self.pop()))
        elif op == OP_ABS:
            a = self.pop()
            self.push(a if digit_sign(a) >= 0 else digit_neg(a))
        elif op == OP_OVER:
            if len(self.stack) >= 2:
                self.push(self.stack[-2])
        elif op == OP_ROT:
            if len(self.stack) >= 3:
                self.stack[-3], self.stack[-2], self.stack[-1] = (
                    self.stack[-2], self.stack[-1], self.stack[-3])
        elif op == OP_STORE:
            addr = digits_to_int(self.pop())
            val = self.pop()
            self.write(addr, digits_to_int(val))
        elif op == OP_FETCH:
            self.push(word(self.read(digits_to_int(self.pop()))))
        elif op == OP_RET:
            if not self.ret:
                self.error = "return stack underflow"
                self.running = False
            else:
                self.pc = self.ret.pop()
        elif op == OP_HALT:
            self.running = False
        else:
            self.error = f"bad basic opcode {op}"
            self.running = False

    def exec_service(self, op: int):
        if op == SV_LIT:
            self.push(word(self.read(self.pc)))
            self.pc += 1
        elif op == SV_OUT:
            self.out.append(str(digits_to_int(self.pop())))
        elif op == SV_IN:
            self.push(word(0))
        elif op == SV_EMIT:
            v = digits_to_int(self.pop())
            if 0 <= v <= 255:
                self.out.append(chr(v))
        else:
            self.error = f"bad service opcode {op}"
            self.running = False

    def exec_macro(self, op: int):
        if op == MAC_ROT:
            self.push(digit_rot(self.pop()))
        elif op == MAC_SQR:
            a = self.pop()
            self.push(digit_mul(a, a))
        elif op == MAC_MIX:
            a = self.pop()
            b = digit_mul(a, a)
            self.push(digit_add(digit_rot(a), b))
        else:
            self.error = f"bad macro opcode {op}"
            self.running = False


# ---------------------------------------------------------------------------
# lock program
# ---------------------------------------------------------------------------

SYMBOLS = "abcdefghijklmnopqrstuvwxyz "   # 27 symbols == 3 digits each
CODE_UNKNOWN = 27

DATA_N = 0
DATA_CHARS = 1            # 40 syllables (1..40)
DATA_I = 42
PRINT_BASE = 43
PRINT_J = 44
CODE_ORIGIN = 45

SECRET_ADDR = 234
DENIED_ADDR = 330

DENIED = "[CODELOCK] KLYUCH NE VERNYY. (-1)"
SECRET = "[CODELOCK] KLYUCH VERNYY. SISTEMA PRIVETSTVUET TEBYA. MASHINA ZHIVA."

# Two independent 18-digit accumulators give a 36-digit fingerprint.  With a
# fixed password length the expected number of accidental collisions is
# negligible, unlike the old single-pass 18-digit fingerprint.
IV1 = 3
IV2 = 70


def encode_password(pw: str) -> List[int]:
    out = []
    for ch in pw.lower():
        idx = SYMBOLS.find(ch)
        out.append(idx if idx >= 0 else CODE_UNKNOWN)
    return out


def hash_password(pw: str, iv: int = IV1) -> int:
    h = iv
    for c in encode_password(pw):
        h = digit_add(digit_rot(word(h)), word(c))
        h = digit_mul(h, h)
        h = digits_to_int(h)
    return h


def decompose18(n: int) -> Tuple[int, int, int]:
    value = wrap(n)
    d0 = value % 729
    if d0 > 364:
        d0 -= 729
    rest = (value - d0) // 729
    d1 = rest % 729
    if d1 > 364:
        d1 -= 729
    d2 = (rest - d1) // 729
    assert -364 <= d2 <= 364, d2
    assert d0 + 729 * d1 + 729 * 729 * d2 == value
    return d0, d1, d2


def emit_target(asm: Assembler, d0: int, d1: int, d2: int) -> None:
    """Push d0 + 3^6*d1 + 3^12*d2 using only 6-digit literals."""
    asm.add("lit", d0)
    asm.add("lit", d1)
    asm.add("lit", 27)
    asm.add("dup")
    asm.add("mul")                     # 3^6
    asm.add("mul")
    asm.add("add")
    asm.add("lit", d2)
    asm.add("lit", 27)
    asm.add("dup")
    asm.add("mul")                     # 3^6
    asm.add("dup")
    asm.add("mul")                     # 3^12
    asm.add("mul")
    asm.add("add")


def build_lock_program(password: str) -> Tuple[List[int], int]:
    target1 = hash_password(password, IV1)
    target2 = hash_password(password, IV2)
    d10, d11, d12 = decompose18(target1)
    d20, d21, d22 = decompose18(target2)
    pw_len = len(password)
    assert 1 <= pw_len <= 40

    asm = Assembler()

    # Exact-length gate: a short collision or a prefix cannot even enter
    # the hash loop.  n is the number of input cells supplied by the host.
    asm.add("lit", DATA_N)
    asm.add("fetch")
    asm.add("lit", pw_len)
    asm.add("cmp")
    asm.add("lit", "init")
    asm.add("jz")
    asm.add("lit", DENIED_ADDR)
    asm.add("call", "print")
    asm.add("halt")

    # even if the entry point is not 0, labels resolve to absolute addresses
    asm.label("init")
    asm.add("lit", IV1)
    asm.add("call", "hash")            # h1
    emit_target(asm, d10, d11, d12)
    asm.add("sub")                     # h1 - target1
    asm.add("lit", "check2")
    asm.add("jz")
    asm.add("lit", DENIED_ADDR)
    asm.add("call", "print")
    asm.add("halt")

    asm.label("check2")
    asm.add("lit", IV2)
    asm.add("call", "hash")            # h2, second pass over the same input
    emit_target(asm, d20, d21, d22)
    asm.add("sub")                     # h2 - target2
    asm.add("lit", "good")
    asm.add("jz")
    asm.add("lit", DENIED_ADDR)
    asm.add("call", "print")
    asm.add("halt")

    asm.label("good")
    asm.add("lit", SECRET_ADDR)
    asm.add("call", "print")
    asm.add("halt")

    # hash(iv): stack [iv] -> [h]; one 18-digit accumulator on the operand
    # stack, exactly as the real machine would keep it.
    asm.label("hash")
    asm.add("lit", 0)
    asm.add("lit", DATA_I)
    asm.add("store")                   # i = 0
    asm.label("hloop")
    asm.add("lit", DATA_I)
    asm.add("fetch")
    asm.add("lit", DATA_N)
    asm.add("fetch")
    asm.add("sub")                     # i - n
    asm.add("lit", "hbody")
    asm.add("jn")                      # continue while i < n
    asm.add("ret")

    asm.label("hbody")
    asm.add("lit", DATA_I)
    asm.add("fetch")
    asm.add("lit", DATA_CHARS)
    asm.add("add")
    asm.add("fetch")                   # h c
    asm.add("swap")
    asm.add("rot")
    asm.add("add")
    asm.add("sqr")                     # h' = (rot(h) + c)^2
    asm.add("lit", DATA_I)
    asm.add("fetch")
    asm.add("lit", 1)
    asm.add("add")
    asm.add("lit", DATA_I)
    asm.add("store")                   # ++i
    asm.add("lit", "hloop")
    asm.add("jmp")

    # print(base): mem[base] = length, chars follow
    asm.label("print")
    asm.add("lit", PRINT_BASE)
    asm.add("store")                   # mem[43] = base
    asm.add("lit", 0)
    asm.add("lit", PRINT_J)
    asm.add("store")                   # j = 0

    asm.label("ploop")
    asm.add("lit", PRINT_J)
    asm.add("fetch")
    asm.add("lit", PRINT_BASE)
    asm.add("fetch")
    asm.add("fetch")                   # len
    asm.add("sub")                     # j - len
    asm.add("lit", "pbody")
    asm.add("jn")
    asm.add("ret")

    asm.label("pbody")
    asm.add("lit", PRINT_BASE)
    asm.add("fetch")
    asm.add("lit", PRINT_J)
    asm.add("fetch")
    asm.add("add")
    asm.add("lit", 1)
    asm.add("add")
    asm.add("fetch")
    asm.add("emit")
    asm.add("lit", PRINT_J)
    asm.add("fetch")
    asm.add("lit", 1)
    asm.add("add")
    asm.add("lit", PRINT_J)
    asm.add("store")
    asm.add("lit", "ploop")
    asm.add("jmp")

    code = asm.assemble(origin=CODE_ORIGIN)
    assert CODE_ORIGIN + len(code) <= SECRET_ADDR, (CODE_ORIGIN + len(code), SECRET_ADDR)

    mem = [0] * MEM_SIZE
    for i, s in enumerate(code):
        mem[CODE_ORIGIN + i] = s

    # strings: length syllable then ASCII codes
    for base, text in ((SECRET_ADDR, SECRET), (DENIED_ADDR, DENIED)):
        mem[base] = len(text)
        for k, ch in enumerate(text):
            mem[base + 1 + k] = ord(ch)

    # the input cells stay zero in the ROM image: the host fills them at run
    # time, so the password never appears in the ciphertext

    assert SECRET_ADDR + 1 + len(SECRET) <= DENIED_ADDR, (
        SECRET_ADDR + 1 + len(SECRET), DENIED_ADDR)
    assert DENIED_ADDR + 1 + len(DENIED) <= ROM_LEN, (
        DENIED_ADDR + 1 + len(DENIED), ROM_LEN)
    return mem, CODE_ORIGIN


# ---------------------------------------------------------------------------
# obfuscation (must match lua/codelock/rom.lua)
# ---------------------------------------------------------------------------

ROM_LEN = 365          # syllables 0..364, all that the program can address
KEY_SEED = 1958


class KeyGen:
    """Park-Miller LCG, digit = seed % 3 - 1."""

    def __init__(self, seed: int = KEY_SEED):
        self.seed = seed

    def next(self) -> int:
        self.seed = (self.seed * 16807) % 2147483647
        return self.seed % 3 - 1


def encrypt_rom(mem: List[int]) -> str:
    digits: List[int] = []
    for i in range(ROM_LEN):
        digits.extend(int_to_digits(mem[i], 6))
    kg = KeyGen()
    enc = [((t + kg.next() + 1) % 3) - 1 for t in digits]
    # pack 5 digits per byte
    assert len(enc) % 5 == 0, len(enc)
    data = bytearray()
    for i in range(0, len(enc), 5):
        n = 0
        for j in range(5):
            n = n * 3 + (enc[i + j] + 1)
        data.append(n)
    return data.hex()


# ---------------------------------------------------------------------------
# tests
# ---------------------------------------------------------------------------


def test_alu(trials: int = 20000) -> None:
    """Cross-check the digit ALU against exact integer arithmetic modulo the word width."""
    rng = random.Random(1958)
    edge = [0, 1, -1, 2, -2, 3, -3, HALF, -HALF, HALF - 1, -HALF + 1,
            3 ** 9, -(3 ** 9), 3 ** 9 - 1, -(3 ** 9 - 1), 12345678, -87654321]
    checks = 0
    for a in edge:
        ta = word(a)
        assert digits_to_int(ta) == a
        assert all(t in (-1, 0, 1) for t in ta)
        assert digits_to_int(digit_neg(ta)) == wrap(-a)
        assert digits_to_int(digit_add(ta, digit_neg(ta))) == 0
        checks += 4
    for _ in range(trials):
        a = rng.randint(-HALF, HALF)
        b = rng.randint(-HALF, HALF)
        c = rng.randint(-HALF, HALF)
        ta, tb, tc = word(a), word(b), word(c)
        assert digits_to_int(digit_add(ta, tb)) == wrap(a + b)
        assert digits_to_int(digit_mul(ta, tb)) == wrap(a * b)
        assert digit_mul(ta, tb) == digit_mul(tb, ta)
        assert digit_mul(ta, digit_add(tb, tc)) == digit_add(
            digit_mul(ta, tb), digit_mul(ta, tc))
        checks += 4
    rotated = word(123456789)
    original = rotated
    for _ in range(W):
        rotated = digit_rot(rotated)
    assert rotated == original
    checks += 1
    print(f"ALU selftest     : {checks} checks, 0 failures")


def run_vm(mem: List[int], pc: int, password: str) -> Tuple[Optional[str], int, Optional[str]]:
    vm = VM(mem, pc)
    chars = encode_password(password)[:40]
    vm.mem[DATA_N] = len(chars)
    for k in range(40):
        vm.mem[DATA_CHARS + k] = chars[k] if k < len(chars) else 0
    vm.run()
    return "".join(vm.out), vm.cycles, vm.error


def main():
    password = "here your pass"
    test_alu()

    mem, pc = build_lock_program(password)
    target1 = hash_password(password, IV1)
    target2 = hash_password(password, IV2)

    print(f"password          : {password!r} ({len(password)} chars)")
    print(f"target 1          : {target1}")
    print(f"target 2          : {target2}")
    print(f"target 1 digits    : {''.join('T01'[t + 1] for t in int_to_digits(target1))}")
    print(f"target 2 digits    : {''.join('T01'[t + 1] for t in int_to_digits(target2))}")
    print(f"code origin       : {pc}")

    code_end = max(i for i in range(SECRET_ADDR) if mem[i] != 0)
    print(f"code end          : {code_end} (length {code_end - pc + 1})")
    print(f"secret string     : {SECRET_ADDR}..{SECRET_ADDR + len(SECRET)}")
    print(f"denied string     : {DENIED_ADDR}..{DENIED_ADDR + len(DENIED)}")
    print(f"rom used up to    : {max(i for i in range(ROM_LEN) if mem[i] != 0)}")

    out, cycles, err = run_vm(mem, pc, password)
    assert out == SECRET and err is None, (out, cycles, err)
    print(f"correct run       : cycles={cycles}, output matches secret")

    out, cycles, err = run_vm(mem, pc, password.upper())
    assert out == SECRET and err is None
    print(f"uppercase run     : cycles={cycles}, accepted")

    wrong = ["brusentsov", "codelock", password[:-1], password + "x",
             "", "mbopou", "a" * len(password), "idina hui"]
    for pw in wrong:
        out, cycles, err = run_vm(mem, pc, pw)
        assert out == DENIED, (pw, out)
        print(f"denied {pw!r:16} -> cycles={cycles}")

    # Prefixes of the real password must not unlock even if the length gate
    # were bypassed: they are denied by the length check first, and their
    # double hash is not the target either.
    for k in range(1, len(password)):
        out, _, _ = run_vm(mem, pc, password[:k])
        assert out == DENIED, password[:k]
    print("prefix check      : every shorter prefix denied")

    # Collision test on full-length passwords: the 36-digit target makes an
    # accidental match astronomically unlikely.
    rng = random.Random(70)
    hits = 0
    n = 200000
    for _ in range(n):
        s = "".join(rng.choice(SYMBOLS) for _ in range(len(password)))
        if hash_password(s, IV1) == target1 and hash_password(s, IV2) == target2:
            hits += 1
            print("COLLISION:", repr(s))
    print(f"collisions over {n} random {len(password)}-char passwords: {hits}")

    # And a mixed-length sweep, mostly to document that length is gated in ROM.
    hits = 0
    for _ in range(50000):
        s = "".join(rng.choice(SYMBOLS) for _ in range(rng.randint(0, 20)))
        if hash_password(s, IV1) == target1 and hash_password(s, IV2) == target2:
            hits += 1
            print("COLLISION (any length):", repr(s))
    print(f"collisions over 50000 mixed-length passwords: {hits}")

    blob = encrypt_rom(mem)
    print(f"rom blob          : {len(blob)} hex chars")

    out_dir = Path(__file__).resolve().parent.parent / "lua" / "codelock"
    out_dir.mkdir(parents=True, exist_ok=True)
    (out_dir / "rom_data.lua").write_text(
        "-- generated by tools/codelock_ref.py -- do not edit\n"
        "CodeLock = CodeLock or {}\n"
        "CodeLock.ROM = {\n"
        f"\tlength = {ROM_LEN},\n"
        f"\tentry = {pc},\n"
        f"\thex = [[{blob}]],\n"
        "}\n",
        encoding="utf-8",
    )
    print(f"wrote {out_dir / 'rom_data.lua'}")


if __name__ == "__main__":
    main()
