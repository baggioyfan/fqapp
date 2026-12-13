package com.fqapp.fqapp

import io.flutter.embedding.engine.FlutterShellArgs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RendererCompatibilityTest {
    @Test fun mt6895HardwareMatches() {
        assertTrue(RendererCompatibility.isAffectedDevice("mt6895", "", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("MT6895", "", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("", "mt6895", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("", "", "MT6895"))
    }

    @Test fun mt6895WithLetterSuffixMatches() {
        // Existing rule: a trailing letter run (e.g. a revision suffix) still matches.
        assertTrue(RendererCompatibility.isAffectedDevice("mt6895z", "", ""))
    }

    @Test fun mt6895WithDigitSuffixDoesNotMatch() {
        assertFalse(RendererCompatibility.isAffectedDevice("mt68952", "", ""))
        assertFalse(RendererCompatibility.isAffectedDevice("mt6893", "", ""))
    }

    @Test fun dimensity8100MatchesInAllNameForms() {
        assertTrue(RendererCompatibility.isAffectedDevice("Dimensity 8100", "", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("dimensity8100", "", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("MediaTek Dimensity 8100", "", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("Dimensity 8100-Max", "", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("Dimensity 8100 Ultra", "", ""))
        assertTrue(RendererCompatibility.isAffectedDevice("MediaTek Dimensity 8100 Ultra", "", ""))
    }

    @Test fun otherDimensityChipsDoNotMatch() {
        assertFalse(RendererCompatibility.isAffectedDevice("Dimensity 8200", "", ""))
        assertFalse(RendererCompatibility.isAffectedDevice("Dimensity 810", "", ""))
        assertFalse(RendererCompatibility.isAffectedDevice("Dimensity 81000", "", ""))
    }

    @Test fun unrelatedHardwareDoesNotMatch() {
        assertFalse(RendererCompatibility.isAffectedDevice("SM8650", "pineapple", ""))
        assertFalse(RendererCompatibility.isAffectedDevice("MT6983", "", "Dimensity 9200"))
        assertFalse(RendererCompatibility.isAffectedDevice("", "", ""))
    }

    @Test fun anySingleFieldMatchingIsEnough() {
        assertTrue(RendererCompatibility.isAffectedDevice("other", "other", "mt6895"))
        assertFalse(RendererCompatibility.isAffectedDevice("other", "other", "other"))
    }

    @Test fun normalizeStripsCaseAndPunctuation() {
        assertEquals("dimensity8100ultra", RendererCompatibility.normalizeDeviceId("Dimensity 8100 Ultra"))
        assertEquals("mt6895", RendererCompatibility.normalizeDeviceId(" MT-6895 "))
        assertEquals("", RendererCompatibility.normalizeDeviceId("---"))
    }

    @Test fun hasHardwareGles2RequiresAtLeastGles2() {
        assertFalse(RendererCompatibility.hasHardwareGles2(0))
        assertFalse(RendererCompatibility.hasHardwareGles2(0x00010000))
        assertFalse(RendererCompatibility.hasHardwareGles2(0x00010001))
        assertTrue(RendererCompatibility.hasHardwareGles2(0x00020000))
        assertTrue(RendererCompatibility.hasHardwareGles2(0x00030000))
        assertTrue(RendererCompatibility.hasHardwareGles2(0x00030002))
        assertTrue(RendererCompatibility.hasHardwareGles2(null))
    }

    @Test fun resolveImpellerOptOutHandlesNoGles2AndChipsetRules() {
        assertEquals(
            RendererCompatibility.ImpellerOptOutReason.NO_HARDWARE_GLES2,
            RendererCompatibility.resolveImpellerOptOut("imx6", "imx6", "", 0),
        )
        assertEquals(
            RendererCompatibility.ImpellerOptOutReason.NO_HARDWARE_GLES2,
            RendererCompatibility.resolveImpellerOptOut("mt6895", "", "", 0),
        )
        assertEquals(
            RendererCompatibility.ImpellerOptOutReason.MT6895_OR_DIMENSITY_8100,
            RendererCompatibility.resolveImpellerOptOut("mt6895", "", "", 0x00030002),
        )
        assertEquals(
            RendererCompatibility.ImpellerOptOutReason.MT6895_OR_DIMENSITY_8100,
            RendererCompatibility.resolveImpellerOptOut("mt6895", "", "", null),
        )
        assertEquals(
            RendererCompatibility.ImpellerOptOutReason.NONE,
            RendererCompatibility.resolveImpellerOptOut("SM8650", "pineapple", "", 0x00030002),
        )
        assertEquals(
            RendererCompatibility.ImpellerOptOutReason.NONE,
            RendererCompatibility.resolveImpellerOptOut("SM8650", "pineapple", "", null),
        )
    }

    @Test fun applyImpellerOptOutReplacesOnlyImpellerFlags() {
        val noGlesArgs = FlutterShellArgs(
            arrayOf(
                "--enable-impeller",
                "--impeller-backend=vulkan",
                "--dart-flags=--foo",
            ),
        )
        RendererCompatibility.applyImpellerOptOut(
            noGlesArgs,
            RendererCompatibility.ImpellerOptOutReason.NO_HARDWARE_GLES2,
        )
        val noGlesSet = noGlesArgs.toArray().toSet()
        assertTrue(FlutterShellArgs.ARG_DISABLE_IMPELLER in noGlesSet)
        assertFalse(FlutterShellArgs.ARG_ENABLE_SOFTWARE_RENDERING in noGlesSet)
        assertTrue("--dart-flags=--foo" in noGlesSet)
        assertFalse("--enable-impeller" in noGlesSet)
        assertFalse("--impeller-backend=vulkan" in noGlesSet)

        val defaultArgs = FlutterShellArgs(arrayOf("--dart-flags=--baz"))
        RendererCompatibility.applyImpellerOptOut(
            defaultArgs,
            RendererCompatibility.ImpellerOptOutReason.NONE,
        )
        assertEquals(setOf("--dart-flags=--baz"), defaultArgs.toArray().toSet())
    }
}
