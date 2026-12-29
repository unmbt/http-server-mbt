name = "unmbt/http-server-mbt"

version = "0.5.0"

readme = "README.md"

repository = "https://github.com/unmbt/http-server-mbt"

license = "MIT"

preferred_target = "native"

options(
  "--moonbit-unstable-prebuild": "build.mbtx",
)

import {
  "unmbt/cac@0.1.3",
}
