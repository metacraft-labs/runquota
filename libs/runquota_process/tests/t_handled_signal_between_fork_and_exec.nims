# The launcher in this binary holds each child between fork and exec until the
# test lets it go (`runquotaHoldBeforeExec` in runquota_process).
switch("define", "runquotaHoldBeforeExec=true")
