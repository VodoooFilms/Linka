package app.linka.client.ui

import app.linka.client.protocol.Proto

// Never start sharing the main desktop unless it was already active.
internal fun resumeTrackpad(notice: Int, requested: Int, active: Int?) =
    notice == 3 && requested == Proto.APP_EXTEND && active == Proto.APP_CONTROL
