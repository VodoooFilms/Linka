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
}
