package io.zeroinnerchat.zero_inner_chat

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Test

class AndroidReceiveTreeTest {
    @Test
    fun successfulRenameUsesTheReturnedDocumentWithoutListingAgain() {
        assertEquals("stored.bin", renameStagedDocument(
            rename = { "stored.bin" },
            isStillStaged = { throw AssertionError("Successful rename must not list again") },
        ))
    }

    @Test
    fun keepsOriginalErrorWhenTheStageIsStillPresent() {
        val failure = IOException("rename failed")
        val reported = assertThrows(IOException::class.java) {
            renameStagedDocument<String>(rename = { throw failure }, isStillStaged = { true })
        }
        assertSame(failure, reported)
    }

    @Test
    fun missingReplyAndMissingStageLeaveTheResultUnconfirmed() {
        assertThrows(UnconfirmedDocumentRename::class.java) {
            renameStagedDocument<String>(rename = { null }, isStillStaged = { false })
        }
    }

    @Test
    fun inaccessibleDirectoryLeavesTheResultUnconfirmed() {
        val failure = IOException("provider disconnected")
        val reported = assertThrows(UnconfirmedDocumentRename::class.java) {
            renameStagedDocument<String>(rename = { throw failure }, isStillStaged = { throw failure })
        }
        assertSame(failure, reported.cause)
    }
}
