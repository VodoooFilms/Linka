.PHONY: check mac android host clean

# Swift assertion harness (wire/crypto/handshake/grants/store).
check:
	cd macos && swift run linka-check

mac:
	cd macos && swift build

android:
	cd android && JAVA_HOME=$${JAVA_HOME:-/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home} \
		ANDROID_HOME=$${ANDROID_HOME:-$$HOME/Library/Android/sdk} \
		./gradlew assembleDebug testDebugUnitTest --console=plain

host:
	cd macos && swift run linka-host

clean:
	rm -rf macos/.build android/app/build android/build android/.gradle
