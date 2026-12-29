package dev.reticle.agent

import org.junit.Test
import kotlin.concurrent.thread
import kotlin.system.measureTimeMillis
import kotlin.test.assertEquals
import kotlin.test.assertTrue

/** How long a capture waits for its frames. Budgets are scaled to keep the gap wide. */
class WebFrameRepliesTest {
    private val round = 400L
    private val grace = 40L
    private val replies = WebFrameBridge.Replies()

    private fun waitFor(vararg paths: String): Pair<Map<String, String>, Long> {
        replies.begin(paths.toList())
        var result = emptyMap<String, String>()
        val took = measureTimeMillis { result = replies.await(round, grace) }
        return result to took
    }

    @Test
    fun aFrameThatNeverAnswersCostsAFullRoundOnlyOnce() {
        assertTrue(waitFor("0").second >= round)
        val (result, took) = waitFor("0")
        assertTrue(took in grace until round, "took $took ms")
        assertEquals(emptyMap(), result)
    }

    @Test
    fun aFrameNotYetKnownToBeSilentStillGetsTheFullRound() {
        waitFor("0")
        thread { Thread.sleep(150); replies.onReply("1", "late") }
        assertEquals(mapOf("1" to "late"), waitFor("0", "1").first)
    }

    @Test
    fun aNewDocumentGetsTheFullRoundAgain() {
        waitFor("0")
        replies.onHello()
        thread { Thread.sleep(150); replies.onReply("0", "loaded") }
        assertEquals(mapOf("0" to "loaded"), waitFor("0").first)
    }

    @Test
    fun anAnswerThatCameTooLateCountsForTheNextRound() {
        waitFor("0")
        replies.onReply("0", "too late")
        thread { Thread.sleep(150); replies.onReply("0", "slow") }
        assertEquals(mapOf("0" to "slow"), waitFor("0").first)
    }

    @Test
    fun theWaitEndsWithTheLastAnswer() {
        thread { Thread.sleep(20); replies.onReply("0", "a"); replies.onReply("1", null) }
        val (result, took) = waitFor("0", "1")
        assertEquals(mapOf("0" to "a"), result)
        assertTrue(took < round, "took $took ms")
    }
}
