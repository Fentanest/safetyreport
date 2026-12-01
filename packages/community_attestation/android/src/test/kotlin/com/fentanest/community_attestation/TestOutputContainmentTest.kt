package com.fentanest.community_attestation

import org.junit.Test
import java.io.File

/**
 * Guards that observation tests record inside the Gradle build folder, never outside the checkout.
 * Paired with P3BarrierImpactObservationTest.record and P2StartupObservationTest.evidence:
 * reverting either to a checkout-escape path fails [noTestSourceWritesOutsideCheckout].
 */
class TestOutputContainmentTest {
    private fun checkout():File =
        generateSequence(File(System.getProperty("user.dir")!!)){it.parentFile}.first {File(it,"contracts/campaign-control-v2").isDirectory}

    @Test fun observationOutputsStayInsideBuildDir() {
        val root=checkout()
        val build=File(root,"build").canonicalFile
        val dirs=listOf(
            File(build,"community_attestation/test-outputs/p3-barrier"),
            File(build,"community_attestation/test-outputs/p2-startup"),
            File(build,"community_attestation/test-outputs/p2-startup-v275-work"),
            File(build,"community_attestation/test-outputs/p2-startup-child-tmp"),
        )
        for(dir in dirs) {
            val canonical=dir.canonicalFile
            check(canonical.toPath().startsWith(build.toPath())){"test output escapes build dir: $canonical"}
        }
    }

    @Test fun noTestSourceWritesOutsideCheckout() {
        val root=checkout()
        val hits=mutableListOf<String>()
        fun isTestSource(relative:String,extension:String):Boolean {
            if(relative.startsWith("test/"))return extension=="dart"
            if(!relative.startsWith("packages/") && !relative.startsWith("android/"))return false
            if(extension=="kt" || extension=="java")return "/src/test/" in "/$relative"
            if(extension=="dart")return "/test/" in "/$relative"
            return false
        }
        for(base in listOf(File(root,"packages"),File(root,"android"),File(root,"test"))) {
            if(!base.isDirectory)continue
            base.walkTopDown().forEach {file ->
                if(!file.isFile)return@forEach
                val relative=root.toPath().relativize(file.toPath()).toString().replace(File.separatorChar,'/')
                if(!isTestSource(relative,file.extension))return@forEach
                val text=file.readText()
                // Built at runtime so this guard's own source does not match the scan.
                val outsideMarker=".." + "/.team"
                if(outsideMarker in text)hits.add("$relative contains $outsideMarker")
            }
        }
        check(hits.isEmpty()){"test sources write outside the checkout:\n"+hits.joinToString("\n")}
    }
}
