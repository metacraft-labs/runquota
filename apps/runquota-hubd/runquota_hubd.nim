## runquota-hubd: the fleet hub (`runquota_fleet_hub/hubd`).

import std/os

import runquota_fleet_hub/hubd

when isMainModule:
  quit runHubd(commandLineParams())
