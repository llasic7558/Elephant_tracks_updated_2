#!/bin/bash

# Test script for ElephantTracks with modern garbage collectors
# This tests the JNI exception handling fixes that enable G1/Shenandoah compatibility

INSTALL_DIR="/Users/luka/Desktop/Honors_Thesis/elephantTracks"
ASMJAR="/Users/luka/Desktop/Honors_Thesis/asm-9.9.jar"
ASM_COMMONS="/Users/luka/Desktop/Honors_Thesis/asm-commons-9.9.jar"
ASM_UTIL="/Users/luka/Desktop/Honors_Thesis/asm-util-9.9.jar"
JAVA_HOME="/Library/Java/JavaVirtualMachines/adoptopenjdk-16.jdk/Contents/Home"

# Compile SimpleTest
echo "Compiling SimpleTest.java..."
${JAVA_HOME}/bin/javac SimpleTest.java

# Clean up old trace files
rm -f test.trace test.names

echo ""
echo "=========================================="
echo "Testing with G1 GC..."
echo "=========================================="

${JAVA_HOME}/bin/java \
  -XX:+UseG1GC \
  -Xbootclasspath/a:${INSTALL_DIR} \
  -agentpath:${INSTALL_DIR}/libElephantTracks.so=optionsFile=et_options.txt \
  SimpleTest

G1_EXIT_CODE=$?

if [ $G1_EXIT_CODE -eq 0 ]; then
    echo "✓ G1 GC test PASSED"
else
    echo "✗ G1 GC test FAILED with exit code $G1_EXIT_CODE"
fi

echo ""
echo "=========================================="
echo "Testing with Shenandoah GC..."
echo "=========================================="

# Clean up
rm -f test.trace test.names

${JAVA_HOME}/bin/java \
  -XX:+UseShenandoahGC \
  -Xbootclasspath/a:${INSTALL_DIR} \
  -agentpath:${INSTALL_DIR}/libElephantTracks.so=optionsFile=et_options.txt \
  SimpleTest

SHENANDOAH_EXIT_CODE=$?

if [ $SHENANDOAH_EXIT_CODE -eq 0 ]; then
    echo "✓ Shenandoah GC test PASSED"
else
    echo "✗ Shenandoah GC test FAILED with exit code $SHENANDOAH_EXIT_CODE"
fi

echo ""
echo "=========================================="
echo "Testing with Serial GC (baseline)..."
echo "=========================================="

# Clean up
rm -f test.trace test.names

${JAVA_HOME}/bin/java \
  -XX:+UseSerialGC \
  -Xbootclasspath/a:${INSTALL_DIR} \
  -agentpath:${INSTALL_DIR}/libElephantTracks.so=optionsFile=et_options.txt \
  SimpleTest

SERIAL_EXIT_CODE=$?

if [ $SERIAL_EXIT_CODE -eq 0 ]; then
    echo "✓ Serial GC test PASSED"
else
    echo "✗ Serial GC test FAILED with exit code $SERIAL_EXIT_CODE"
fi

echo ""
echo "=========================================="
echo "Test Summary"
echo "=========================================="
echo "G1 GC:        $([ $G1_EXIT_CODE -eq 0 ] && echo 'PASS' || echo 'FAIL')"
echo "Shenandoah:   $([ $SHENANDOAH_EXIT_CODE -eq 0 ] && echo 'PASS' || echo 'FAIL')"
echo "Serial GC:    $([ $SERIAL_EXIT_CODE -eq 0 ] && echo 'PASS' || echo 'FAIL')"
echo "=========================================="

# Exit with failure if any test failed
if [ $G1_EXIT_CODE -ne 0 ] || [ $SHENANDOAH_EXIT_CODE -ne 0 ] || [ $SERIAL_EXIT_CODE -ne 0 ]; then
    exit 1
fi

exit 0
