"""Write a command's report or `error:` message where its stream can take it. A stream that cannot (closed,
a pipe nobody reads) loses the text and nothing else: the exit code says what the run did."""
import os


def write(stream, text):
    if stream is None:  # the command was started with the stream closed
        return
    try:
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(errors="backslashreplace")
        stream.write(text)
        stream.flush()
    except OSError:
        # What the stream still buffers goes nowhere, so the flush at exit cannot fail either.
        nowhere = os.open(os.devnull, os.O_WRONLY)
        os.dup2(nowhere, stream.fileno())
        os.close(nowhere)
