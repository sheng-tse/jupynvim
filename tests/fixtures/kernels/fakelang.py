"""A Jupyter kernel that says it is another language.

It runs on ipykernel's kernel base class, so it speaks the real protocol, but
its kernel_info_reply names the language given with --lang. The tests use it
for the languages a machine may not have a kernel for (Julia, R): the language
label, the red ERROR output of an IJulia or IRkernel error, and escape
sequences in plain output.

  python fakelang.py -f CONNECTION_FILE --lang julia

Execution:
  error:TEXT   an error output (ename LoadError, evalue TEXT, a traceback in
               bright red and gray, as IJulia prints one), status error
  anything else   a stdout stream of the code with every backslash-e (the two
               characters) turned into ESC, status ok

A kernelspec for it must hold {"jupynvim": {"ports": "reserved"}} in its
metadata, as IJulia's and IRkernel's do not write their ports back either.
"""

import sys

from ipykernel.kernelapp import IPKernelApp
from ipykernel.kernelbase import Kernel

EXT = {"julia": ".jl", "r": ".r"}


def _split_argv(argv):
    """The language name and the arguments ipykernel's app reads."""
    lang = "julia"
    rest = []
    it = iter(argv)
    for a in it:
        if a == "--lang":
            lang = next(it, lang)
        elif a.startswith("--lang="):
            lang = a.split("=", 1)[1]
        else:
            rest.append(a)
    return lang, rest


class FakeLangKernel(Kernel):
    implementation = "fakelang"
    implementation_version = "1.0"
    banner = "fakelang kernel"
    language = "julia"
    language_info = {
        "name": "julia",
        "mimetype": "text/plain",
        "file_extension": ".jl",
    }

    def do_execute(self, code, silent, *args, **kwargs):
        if code.startswith("error:"):
            text = code[len("error:"):]
            tb = [
                "\x1b[91mERROR: \x1b[39m" + text,
                "\x1b[90mStacktrace: [1] top-level scope\x1b[39m",
            ]
            err = {"ename": "LoadError", "evalue": text, "traceback": tb}
            if not silent:
                self.send_response(self.iopub_socket, "error", err)
            return dict(err, status="error", execution_count=self.execution_count)
        if not silent:
            out = {"name": "stdout", "text": code.replace("\\e", "\x1b")}
            self.send_response(self.iopub_socket, "stream", out)
        return {
            "status": "ok",
            "execution_count": self.execution_count,
            "payload": [],
            "user_expressions": {},
        }

    def do_complete(self, code, cursor_pos):
        return {
            "status": "ok",
            "matches": [],
            "cursor_start": cursor_pos,
            "cursor_end": cursor_pos,
            "metadata": {},
        }

    def do_inspect(self, code, cursor_pos, detail_level=0, omit_sections=()):
        return {"status": "ok", "found": False, "data": {}, "metadata": {}}

    def do_is_complete(self, code):
        return {"status": "complete"}


if __name__ == "__main__":
    name, argv = _split_argv(sys.argv[1:])
    FakeLangKernel.language = name
    FakeLangKernel.language_info = {
        "name": name,
        "mimetype": "text/plain",
        "file_extension": EXT.get(name.lower(), "." + name),
    }
    IPKernelApp.launch_instance(kernel_class=FakeLangKernel, argv=argv)
