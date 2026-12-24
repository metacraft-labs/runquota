## The parts byte of `InspectionRequest` and `InspectionResponse`
## (`InspectionPartsMinor`): what is on the wire with and without it, and
## that the pieces join to the text they were cut from.
##
## Mutations: an off-by-one in a piece's end fails "the pieces join";
## accepting an empty piece that promises another fails the last case.

import std/[strutils, unittest]

import runquota_core
import runquota_protocol

proc text(msg: InspectionRequestMessage): string =
  msg.subject & " " & $msg.sessionId.value & " " & $msg.acceptsParts

suite "inspection_parts_codec":
  test "a request without the byte is what older daemons read":
    let plain = InspectionRequestMessage(subject: "status",
      sessionId: sessionId(7))
    var asked = plain
    asked.acceptsParts = true
    check encodeInspectionRequest(asked) ==
      encodeInspectionRequest(plain) & "\x01"
    var back: InspectionRequestMessage
    check decodeInspectionRequest(encodeInspectionRequest(plain), back)
    check back.text == plain.text
    check decodeInspectionRequest(encodeInspectionRequest(asked), back)
    check back.text == asked.text
    check not decodeInspectionRequest(encodeInspectionRequest(plain) & "\x02",
      back)
    check not decodeInspectionRequest(encodeInspectionRequest(asked) & "\x01",
      back)

  test "the pieces join, each in a frame, and only the last ends the answer":
    let asked = InspectionRequestMessage(subject: "s", acceptsParts: true)
    for size in [0, 1, InspectionPartBytes - 1, InspectionPartBytes,
        InspectionPartBytes + 1, 2 * InspectionPartBytes,
        2 * InspectionPartBytes + 5]:
      var text = newString(size)
      for i in 0 ..< size:
        text[i] = char(ord('a') + i mod 23)
      var joined = ""
      var ends = 0
      var frames = 0
      for part in inspectionAnswer(asked, text):
        let payload = encodeInspectionResponse(part)
        check payload.len <= int(DefaultMaxFrameBytes)
        var back: InspectionResponseMessage
        check decodeInspectionResponse(payload, back)
        check back.inParts
        check ends == 0
        joined.add(back.json)
        inc frames
        if not back.more: inc ends
      check joined == text
      check ends == 1
      check frames == max(1, (size + InspectionPartBytes - 1) div
        InspectionPartBytes)

  test "a request without the byte is answered in one message as before":
    let text = repeat('x', InspectionPartBytes + 1)
    var answers: seq[InspectionResponseMessage] = @[]
    for part in inspectionAnswer(InspectionRequestMessage(subject: "s"), text):
      answers.add(part)
    check answers == @[InspectionResponseMessage(json: text)]

  test "a piece that is empty and promises another is refused":
    let empty = encodeInspectionResponse(InspectionResponseMessage(json: ""))
    var back: InspectionResponseMessage
    check decodeInspectionResponse(empty & "\x00", back)
    check not decodeInspectionResponse(empty & "\x01", back)
    check not decodeInspectionResponse(empty & "\x02", back)
