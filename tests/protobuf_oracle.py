"""Generate synthetic wire bytes in CI with two independent Python codecs."""
import base64
import json
import sys
from pathlib import Path

from blackboxprotobuf import decode_message, encode_message
from construct import Bytes, Int32ul, Rebuild, Struct, Terminated, len_, this

SCHEMA = {
    "1": {"type": "sint", "name": "delta"},
    "2": {
        "type": "message",
        "name": "setting",
        "message_typedef": {"1": {"type": "string", "name": "label"}},
    },
    "3": {"type": "packed_sint", "name": "samples"},
    "4": {"type": "float", "name": "threshold"},
}
FRAME_CAPACITY = 128
FRAME = Struct(
    "length" / Rebuild(Int32ul, len_(this.message)),
    "message" / Bytes(this.length),
    "padding" / Bytes(FRAME_CAPACITY - 4 - this.length),
    Terminated,
)


def frame(message):
    blob = FRAME.build(dict(message=message, padding=bytes(FRAME_CAPACITY - 4 - len(message))))
    parsed = FRAME.parse(blob)
    assert parsed.message == message and not any(parsed.padding)
    return blob


def message(values):
    blob = bytes(encode_message(values, SCHEMA))
    decoded, typedef = decode_message(blob, SCHEMA)
    assert decoded == values
    assert bytes(encode_message(decoded, typedef)) == blob
    return blob, typedef


def main(destination):
    initial, typedef = message(dict(delta=-1, setting=dict(label="old"), samples=[-1, 2], threshold=1.5))
    expected, _ = message(dict(delta=-64, setting=dict(label="longer"), samples=[-2, 64], threshold=2.5))
    result = dict(
        typedef=typedef,
        initial=base64.b64encode(frame(initial)).decode("ascii"),
        expected=base64.b64encode(frame(expected)).decode("ascii"),
    )
    destination.write_text(json.dumps(result), encoding="utf-8")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
