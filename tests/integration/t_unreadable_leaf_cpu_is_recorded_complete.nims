# This test stands for a leaf whose `cpu.stat` cannot be read: the launcher is
# compiled to look for it under a name that does not exist
# (`runquotaHideMemoryFile`).
switch("define", "runquotaHideMemoryFile=cpu.stat")
