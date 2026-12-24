package io.modelcontextprotocol.kotlin.sdk.conformance

import io.ktor.utils.io.streams.asInput
import io.modelcontextprotocol.kotlin.sdk.server.StdioServerTransport
import kotlinx.coroutines.Job
import kotlinx.coroutines.runBlocking
import kotlinx.io.asSink
import kotlinx.io.buffered

// The conformance server's tools, resources and prompts over stdio, wired like samples/weather-stdio-server.
fun main() {
    val server = createConformanceServer()
    val transport = StdioServerTransport(
        input = System.`in`.asInput(),
        output = System.out.asSink().buffered(),
    )
    runBlocking {
        val session = server.createSession(transport)
        val done = Job()
        session.onClose { done.complete() }
        done.join()
    }
}
