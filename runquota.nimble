version = "0.1.3"
author = "Metacraft Labs"
description = "RunQuota local resource lease coordinator"
license = "MIT"
requires "nim >= 2.2.0"

task build, "Build all application entry points":
  exec "just build"

task test, "Run the test suite":
  exec "just test"
