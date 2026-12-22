#!/usr/bin/env python3
"""Execute ShareStore's text intake on the JVM, without Gradle/app builds.

Uses kotlinc on PATH, or Kotlin 2.1.20 already in the Gradle cache (no downloads).
Only Android Intent/ClipData/Uri value shapes are substituted. This is not a
Parcelable, device, ContentResolver, or full ShareStore staging integration test.
"""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


HERE = Path(__file__).resolve().parent


def run(command):
    subprocess.run([str(value) for value in command], check=True, timeout=120)


def main():
    source = (HERE.parent / "app/src/main/kotlin/cz/zcloud/jay/ShareStore.kt").read_text()
    start = source.index("    private fun sharedContent(")
    end = source.index("\n    }", start) + len("\n    }")
    # Extract the production method verbatim, changing only private visibility.
    method = source[start:end].replace("private fun", "fun", 1)
    assert "val (combined, files) = sharedContent(intent)" in source
    fixture = (HERE / "ShareStoreTextTest.kt").read_text()
    scratch = Path(os.environ.get("TMPDIR", Path.home() / ".hermes/cache/scratch"))
    scratch.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="share-store-text-", dir=scratch) as temporary:
        temporary = Path(temporary)
        test = temporary / "ShareStoreTextTest.kt"
        test.write_text(fixture + "\nobject ShareStore {\n" + method + "\n}\n")
        output = temporary / "classes"
        compiler = shutil.which("kotlinc")
        if compiler:
            run([compiler, test, "-d", output])
            runner = shutil.which("kotlin")
            if not runner:
                raise RuntimeError("kotlin runner required alongside kotlinc")
            run([runner, "-classpath", output, "ShareStoreTextTestKt"])
        else:
            cache = Path(os.environ.get("GRADLE_USER_HOME", Path.home() / ".gradle")) / "caches/modules-2/files-2.1"

            def jar(group, artifact, version):
                matches = sorted((cache / group / artifact / version).glob("*/*.jar"))
                if not matches:
                    raise RuntimeError(f"Missing cached {artifact}:{version}; install kotlinc to run this test")
                return matches[0]

            version = "2.1.20"
            stdlib = jar("org.jetbrains.kotlin", "kotlin-stdlib", version)
            annotations = jar("org.jetbrains", "annotations", "13.0")
            jars = [jar("org.jetbrains.kotlin", artifact, version) for artifact in (
                "kotlin-compiler-embeddable", "kotlin-stdlib", "kotlin-script-runtime", "kotlin-reflect")]
            jars += [annotations, jar("org.jetbrains.intellij.deps", "trove4j", "1.0.20200330"),
                     jar("org.jetbrains.kotlinx", "kotlinx-coroutines-core-jvm", "1.8.0")]
            run(["java", "-cp", os.pathsep.join(map(str, jars)),
                 "org.jetbrains.kotlin.cli.jvm.K2JVMCompiler", "-no-stdlib", "-no-reflect",
                 "-classpath", os.pathsep.join(map(str, [stdlib, annotations])), "-d", output, test])
            run(["java", "-cp", os.pathsep.join(map(str, [output, stdlib])), "ShareStoreTextTestKt"])


if __name__ == "__main__":
    main()
