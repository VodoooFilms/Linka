package app.linka.client.ui

import app.linka.client.protocol.Proto
import org.junit.Assert.*
import org.junit.Test

class ModeRecoveryTest {
    @Test fun returnsOnce() {
        assertTrue(resumeTrackpad(3, Proto.APP_EXTEND, Proto.APP_CONTROL))
        assertFalse(resumeTrackpad(3, Proto.APP_CONTROL, Proto.APP_CONTROL))
    }

    @Test fun respectsPrivacyAndPermissions() {
        assertFalse(resumeTrackpad(3, Proto.APP_EXTEND, null))
        assertFalse(resumeTrackpad(3, Proto.APP_EXTEND, Proto.APP_EXTEND))
        assertFalse(resumeTrackpad(2, Proto.APP_EXTEND, Proto.APP_CONTROL))
    }

    @Test fun onlyFailedReturnToExtendScansOnce() {
        assertTrue(scanForExtend(3, Proto.APP_EXTEND, Proto.APP_CONTROL, true))
        assertFalse(scanForExtend(3, Proto.APP_EXTEND, null, false))
        assertFalse(scanForExtend(3, Proto.APP_EXTEND, Proto.APP_EXTEND, false))
        assertFalse(scanForExtend(3, Proto.APP_CONTROL, Proto.APP_CONTROL, true))
        assertFalse(scanForExtend(2, Proto.APP_EXTEND, Proto.APP_CONTROL, true))
        assertFalse(scanForExtend(3, Proto.APP_EXTEND, Proto.APP_CONTROL, false))
    }

    @Test fun guidedSetupWaitsWithoutRescanOrTrackpadFallback() {
        assertTrue(extendSetupNotice(7))
        assertFalse(extendSetupNotice(3))
        assertFalse(resumeTrackpad(7, Proto.APP_EXTEND, Proto.APP_CONTROL))
        assertFalse(scanForExtend(7, Proto.APP_EXTEND, Proto.APP_CONTROL, true))
        assertFalse(scanForExtend(7, Proto.APP_EXTEND, null, true))
    }

    @Test fun portraitStartupIgnoresFlatAndHorizontalReadings() {
        for (degrees in listOf(0, 10, 340, 359)) assertTrue(upright(degrees))
        for (degrees in listOf(-1, 90, 180, 270)) assertFalse(upright(degrees))
    }
}
