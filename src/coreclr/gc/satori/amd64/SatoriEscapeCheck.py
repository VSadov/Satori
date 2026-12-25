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

# The k registers are the AVX-512 masks. vzeroupper and vzeroall change the registers without naming them.
VECTOR_REGISTER = re.compile(r"(?<![\w@?$])([xyz]mm\d+|k[0-7]|vzero\w+)(?![\w@?$])")

# A call or a jump to another function. In the same function the target is an address or a label, which starts with $.
CALL = re.compile(r"(?:call|j\w+)\s+(?![0-9A-F]{16}$|\$)(.+)")

# The function that checks the stack uses only general registers. After a failed assert the registers do not matter.
ALLOWED_CALL = re.compile(r"\?EscapeReachable@SatoriRegion@@|__security_check_cookie$|DbgAssertDialog$|_CrtDbgReportW$|_wassert$")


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
functions = disassemble(linker, obj)

# SatoriEscapeWorker and everything in this file that it calls
reachable = ["SatoriEscapeWorker"]
for name in reachable:
    for instruction in functions.get(name, []):
        if VECTOR_REGISTER.search(instruction):
            fail(f"{name} uses a vector register: {instruction}")

        call = CALL.match(instruction)
        if call:
            target = call[1]
            # Nothing is inlined in Debug builds, thus there only the registers are checked.
            if config.lower() != "debug" and not ALLOWED_CALL.match(target):
                fail(f"{name} has a call that is not inlined: {target}")
            if target in functions and target not in reachable:
                reachable.append(target)

# There is always at least EscapeReachable. If not, there is no code in the file, or it was not recognized.
if len(reachable) == 1:
    fail(f"cannot find the code in {obj}")
