## The room a first run's memory cap must have before it is granted
## (`memory_caps.budgetCapRoomNeeded`). A lease with no learned or declared
## cap is capped at the memory not promised to other work at its grant; a
## grant into less than the command is known to need is a kill waiting to
## happen, so the grant waits for this much room instead.
##
## Pure arithmetic, no daemon: the daemon's use of it (the wait and its
## reason, and that the queue still moves) is
## `tests/integration/t_first_run_waits_for_memory_room`.
##
## Each case names the change that makes it fail.

import std/unittest

import runquota_core/memory_cap
import runquota_daemon/memory_caps

const
  MiB = 1024'u64 * 1024'u64
  GiB = 1024'u64 * MiB

suite "room for a first run's memory cap":
  test "the floor is 1 GiB, or a sixteenth of a machine under 16 GiB":
    # Mutation: a floor of 1 GiB everywhere (a 4 GiB test machine could
    # run only three first runs at once), or a sixteenth everywhere.
    check budgetCapRoomFloor(106'u64 * GiB) == MinLearnedMemoryCapBytes
    check budgetCapRoomFloor(16'u64 * GiB) == 1'u64 * GiB
    check budgetCapRoomFloor(4096'u64 * MiB) == 256'u64 * MiB

  test "nothing recorded and nothing stated: the floor":
    check budgetCapRoomNeeded(0, 0, 0, 0, 106'u64 * GiB) == 1'u64 * GiB

  test "a stated peak replaces the floor, both ways":
    # Mutation: the floor kept under a smaller statement, or the statement
    # ignored.
    check budgetCapRoomNeeded(32'u64 * MiB, 0, 0, 0, 106'u64 * GiB) ==
      32'u64 * MiB
    check budgetCapRoomNeeded(3'u64 * GiB, 0, 0, 0, 106'u64 * GiB) ==
      3'u64 * GiB

  test "what the command reached raises it, a killed run's peak included":
    # Each recorded figure counts alone, the larger ones winning. Mutation:
    # dropping any of the three.
    check budgetCapRoomNeeded(0, 2100'u64 * MiB, 0, 0, 106'u64 * GiB) ==
      2100'u64 * MiB
    check budgetCapRoomNeeded(0, 0, 1500'u64 * MiB, 0, 106'u64 * GiB) ==
      1500'u64 * MiB
    check budgetCapRoomNeeded(0, 0, 0, 1200'u64 * MiB, 106'u64 * GiB) ==
      1200'u64 * MiB

  test "a stated peak wins over everything recorded, as it does for admission":
    # Mutation: the recorded figures still raising a statement, so that a
    # caller who knows this run is small waits for room for an old large
    # one, which nothing it can say would lower.
    check budgetCapRoomNeeded(8'u64 * GiB, 103'u64 * GiB, 0, 0,
      106'u64 * GiB) == 8'u64 * GiB
    check budgetCapRoomNeeded(8'u64 * GiB, 0, 40'u64 * GiB, 0,
      106'u64 * GiB) == 8'u64 * GiB
    check budgetCapRoomNeeded(8'u64 * GiB, 0, 0, 103'u64 * GiB,
      106'u64 * GiB) == 8'u64 * GiB

  test "never above the budget":
    # Mutation: no clamp, which would make the request wait for room no
    # machine has.
    check budgetCapRoomNeeded(0, 200'u64 * GiB, 0, 0, 106'u64 * GiB) ==
      106'u64 * GiB
    check budgetCapRoomNeeded(200'u64 * GiB, 0, 0, 0, 106'u64 * GiB) ==
      106'u64 * GiB

  test "never above what other classes' reservations leave of it":
    # Mutation: the clamp at the budget alone, for a recorded or a stated
    # figure, which waits for room no request of this class can have.
    check budgetCapRoomNeeded(0, 0, 0, 26'u64 * GiB, 32'u64 * GiB,
      8'u64 * GiB) == 24'u64 * GiB
    check budgetCapRoomNeeded(26'u64 * GiB, 0, 0, 0, 32'u64 * GiB,
      8'u64 * GiB) == 24'u64 * GiB
    check budgetCapRoomNeeded(0, 0, 0, 20'u64 * GiB, 32'u64 * GiB,
      8'u64 * GiB) == 20'u64 * GiB
    # The floor too, and a reservation of everything asks for nothing.
    check budgetCapRoomNeeded(0, 0, 0, 0, 32'u64 * GiB,
      32'u64 * GiB - 512'u64 * MiB) == 512'u64 * MiB
    check budgetCapRoomNeeded(0, 0, 0, 0, 32'u64 * GiB, 40'u64 * GiB) == 0
