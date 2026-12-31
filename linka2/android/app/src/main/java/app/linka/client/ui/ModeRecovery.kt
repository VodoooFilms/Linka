package app.linka.client.ui

import app.linka.client.protocol.Proto

// Never start sharing the main desktop unless it was already active.
internal fun resumeTrackpad(notice: Int, requested: Int, active: Int?) =
    notice == 3 && requested == Proto.APP_EXTEND && active == Proto.APP_CONTROL

// Recovery is limited to a deliberate Trackpad -> Extend switch. A QR
// connection starts directly in Extend, so it cannot trigger another scan.
internal fun scanForExtend(code: Int, requested: Int, active: Int?, switching: Boolean) =
    switching && resumeTrackpad(code, requested, active)

// Guided Extend setup is a blocking wait, not a failure: stay connected and
// wait for the Mac to finish setup and send CONFIG.
internal fun extendSetupNotice(code: Int) = code == 7

internal fun upright(degrees: Int) = degrees in 0..25 || degrees in 335..359
