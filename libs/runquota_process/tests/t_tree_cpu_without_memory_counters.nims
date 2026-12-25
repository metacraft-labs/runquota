# This test stands for a leaf whose memory counters cannot be read (no memory
# controller): the launcher is compiled to look for `memory.events.local`
# under a name that does not exist (`runquotaHideMemoryFile`).
switch("define", "runquotaHideMemoryFile=memory.events.local")
