package com.fqapp.fqapp

private val diagnosticUrl = Regex("""(?i)\b(?:https?|file)://[^\s"'<>]+""")

/** Keep each cause visible even if an outer exception has a very large message. */
internal fun nativePlaybackExceptionChain(error: Throwable): List<Map<String, String>> =
    generateSequence(error) { it.cause }.take(8).map { cause ->
        mapOf(
            "type" to cause.javaClass.name,
            "message" to (cause.message ?: "")
                .replace(diagnosticUrl, "<redacted-url>").take(2048),
            "stackTrace" to cause.stackTrace.take(48).joinToString("\n") { "\tat $it" },
        )
    }.toList()
