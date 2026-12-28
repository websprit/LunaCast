name = "websprit/lunacast"

version = "0.2.12"

readme = "README.md"

repository = "https://github.com/websprit/LunaCast"

license = "Apache-2.0"

keywords = [ "moq", "quic", "webtransport", "sfu", "relay", "media" ]

preferred_target = "native"

description = "A MoonBit Media over QUIC relay and SFU with a portable protocol core"

import {
  "moonbitlang/async@0.22.11",
  "moonbitstack/mooncrypt@0.5.3",
  "moonbitstack/mooncred@0.8.2",
  "moonbitstack/moonseed@0.2.2",
  "moonbitstack/moonvar@0.3.2",
  "moonbitstack/moontls@0.10.5",
  "websprit/moonquic@0.4.2",
  "moonbitstack/moonhttp@0.16.1",
  "moonbitstack/moonzip@0.4.2",
}
