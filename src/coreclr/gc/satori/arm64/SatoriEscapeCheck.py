# Copyright (c) 2025 Vladimir Sadov
#
# Permission is hereby granted, free of charge, to any person
# obtaining a copy of this software and associated documentation
# files (the "Software"), to deal in the Software without
# restriction, including without limitation the rights to use,
# copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the
# Software is furnished to do so, subject to the following
# conditions:
#
# The above copyright notice and this permission notice shall be
# included in all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
# EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
# OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
# NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
# HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
# WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
# FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
# OTHER DEALINGS IN THE SOFTWARE.
#
# SatoriEscapeCheck.py
#

# SatoriEscapeCheck.py <link.exe> <configuration> <object file of SatoriEscape.cpp>
#
# Fails the build if the code that the write barriers run when an object escapes may change vector registers.
# This is for MSVC, which has no option to not use them. See the comments at SatoriEscapeWorker.

import re
import subprocess
import sys

# v, its parts (q, d, s, h, b) and the SVE registers (z, p)
VECTOR_REGISTER = re.compile(r"(?<![\w@?$])[vqdshbzp]\d+(?![\w@?$])")

# A call or a jump to another function. In the same function the target is a label, which starts with $.
# (conditional branches always stay in the same function)
CALL = re.compile(r"b[lr]*\s+(?!\$)(.+)")

# The functions that check the stack use only general registers. After a failed assert the registers do not matter.
ALLOWED_CALL = r"__security_(push|pop)_cookie$|DbgAssertDialog$|_CrtDbgReportW$|_wassert$"

# Debug builds check the stack more (/RTC1) and contain the code for includeCollectibleAllocator, which is false here.
ALLOWED_CALL_IN_DEBUG = ALLOWED_CALL + r"|_RTC_CheckStackVars$|__RTC_memset$|\?GetLoaderAllocatorObjectForGC@GCToEEInterface@@"


def fail(message):
    # ?function@class@@... -> class::function
    message = re.sub(r"\?(\w+)@(\w+)@@[\w@?$]*", r"\2::\1", message)
    # MSBuild recognizes errors in this format.
    sys.exit(f"SatoriEscape.cpp : error : {message} (see the comments at SatoriEscapeWorker)")


def disassemble(linker, obj):
    dump = subprocess.run([linker, "/dump", "/nologo", "/disasm:nobytes", obj], stdout=subprocess.PIPE, check=True).stdout
    functions = {}
    for line in dump.decode("ascii", "replace").splitlines():
        if re.match(r"[^\s$].*:$", line):
            code = functions.setdefault(re.split("[ :]", line)[0], [])
        elif re.match(r"  [0-9A-F]{16}: ", line):
            code.append(" ".join(line[20:].split()))
    return functions


linker, config, obj = sys.argv[1:]
debug = config.lower() == "debug"
allowed_call = ALLOWED_CALL_IN_DEBUG if debug else ALLOWED_CALL
functions = disassemble(linker, obj)

# SatoriEscapeWorker and everything in this file that it calls
reachable = ["SatoriEscapeWorker"]
for name in reachable:
    for instruction in functions.get(name, []):
        if VECTOR_REGISTER.search(instruction):
            fail(f"{name} uses a vector register: {instruction}")

        call = CALL.match(instruction)
        if call and not re.match(allowed_call, call[1]):
            target = call[1]
            if target not in functions:
                fail(f"{name} calls something outside of this file: {target}")
            # Nothing is inlined in Debug builds.
            if not debug and not target.startswith("?EscapeReachable@SatoriRegion@@"):
                fail(f"{name} has a call that is not inlined: {target}")
            if target not in reachable:
                reachable.append(target)

# There is always at least EscapeReachable. If not, there is no code in the file, or it was not recognized.
if len(reachable) == 1:
    fail(f"cannot find the code in {obj}")
