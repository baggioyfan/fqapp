package com.fqapp.fqapp

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.util.Log
import io.flutter.embedding.engine.FlutterShellArgs
import java.util.Locale

/**
 * Startup rendering backend policy for Android devices with known GPU driver
 * artifacts (#14, MT6895/Dimensity 8100) or without hardware OpenGL ES 2.0
 * support (reqGlEsVersion < 0x20000, where Flutter renders through a CPU GLES
 * wrapper such as SwiftShader).
 */
internal object RendererCompatibility {
    internal const val GLES_2_0_VERSION = 0x00020000

    internal enum class ImpellerOptOutReason {
        NONE,
        MT6895_OR_DIMENSITY_8100,
        NO_HARDWARE_GLES2,
    }

    // Note: affected chipset scope and release flag behavior — see
    // .agents/notes/implemented/bug-fix/2026-10-15-mt6895-renderer-compatibility.md.
    private val platformId = Regex("^mt6895(?:[a-z].*)?$")
    private val productName = Regex("^(?:mediatek)?dimensity8100(?:max|ultra)?$")

    /**
     * Pure device-match predicate, extracted from [configure] so the
     * matching rule is unit-testable without Android statics (Build.*).
     * Matching is on the normalized id: lowercased, non-alphanumerics
     * stripped, so "Dimensity 8100", "dimensity8100" and "MediaTek
     * Dimensity 8100 Ultra" all hit the same rule.
     */
    internal fun isAffectedDevice(hardware: String, board: String, socModel: String): Boolean =
        listOf(hardware, board, socModel).any { value ->
            val normalized = normalizeDeviceId(value)
            platformId.matches(normalized) || productName.matches(normalized)
        }

    internal fun normalizeDeviceId(value: String): String =
        value.lowercase(Locale.ROOT).filter { it.isLetterOrDigit() }

    /**
     * Returns false when the platform does not advertise OpenGL ES 2.0+
     * (e.g. GL_ES_VERSION_UNDEFINED = 0 or GLES 1.x only). Null (query
     * unavailable) conservatively assumes hardware GLES 2.0+ is present.
     */
    internal fun hasHardwareGles2(reqGlEsVersion: Int?): Boolean =
        reqGlEsVersion == null || reqGlEsVersion >= GLES_2_0_VERSION

    fun queryReqGlEsVersion(context: Context): Int? = try {
        (context.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager)
            ?.deviceConfigurationInfo
            ?.reqGlEsVersion
    } catch (_: Throwable) {
        null
    }

    fun hasHardwareGles2(context: Context): Boolean =
        hasHardwareGles2(queryReqGlEsVersion(context))

    internal fun resolveImpellerOptOut(
        hardware: String,
        board: String,
        socModel: String,
        reqGlEsVersion: Int?,
    ): ImpellerOptOutReason = when {
        !hasHardwareGles2(reqGlEsVersion) -> ImpellerOptOutReason.NO_HARDWARE_GLES2
        isAffectedDevice(hardware, board, socModel) -> ImpellerOptOutReason.MT6895_OR_DIMENSITY_8100
        else -> ImpellerOptOutReason.NONE
    }

    internal fun applyImpellerOptOut(args: FlutterShellArgs, reason: ImpellerOptOutReason) {
        if (reason == ImpellerOptOutReason.NONE) return

        // FlutterShellArgs is a HashSet, so retaining contradictory values would
        // leave precedence to iteration order. Preserve every unrelated flag.
        for (arg in args.toArray()) {
            if (arg == "--enable-impeller" || arg.startsWith("--enable-impeller=") ||
                arg.startsWith("--impeller-backend=")
            ) {
                args.remove(arg)
            }
        }
        // Flutter 3.50+ disallows --enable-software-rendering in release builds,
        // so devices without hardware GLES 2.0 still opt out of Impeller to
        // Skia/OpenGL ES and let Dart disable heavy fragment shaders/blurs via
        // the fqapp/renderer capability channel.
        args.add(FlutterShellArgs.ARG_DISABLE_IMPELLER)
    }

    fun configure(context: Context, args: FlutterShellArgs) {
        val socModel = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Build.SOC_MODEL
        } else {
            ""
        }
        val reqGlEsVersion = queryReqGlEsVersion(context)
        val reason = resolveImpellerOptOut(Build.HARDWARE, Build.BOARD, socModel, reqGlEsVersion)
        applyImpellerOptOut(args, reason)
        when (reason) {
            ImpellerOptOutReason.NO_HARDWARE_GLES2 ->
                Log.i(
                    "FqRenderer",
                    "policy=skia-opengles reason=no-gles2 reqGlEsVersion=0x${reqGlEsVersion?.toString(16)}",
                )

            ImpellerOptOutReason.MT6895_OR_DIMENSITY_8100 ->
                Log.i("FqRenderer", "policy=skia-opengles reason=mt6895-or-dimensity8100")

            ImpellerOptOutReason.NONE -> Unit
        }
    }
}
