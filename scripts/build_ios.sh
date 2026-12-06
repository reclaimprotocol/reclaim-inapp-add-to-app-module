#!/usr/bin/env bash

# Builds the Reclaim iOS xcframeworks with Swift Package Manager, following
# Flutter's add-to-app guidance (`flutter build swift-package`). CocoaPods is
# not used: its trunk is read-only, and every plugin supports Swift Package
# Manager.
#
# Output: dist/ios/$VERSION/ReclaimXCFrameworks.tar.gz with one signed
# xcframework each for Flutter, App, Dart native assets, and
# FlutterPluginRegistrant (which links every plugin).

set -ex;

export VERSION=$(grep '^version:' pubspec.yaml | sed -e 's/version: //')

DIST_IOS=./dist/ios/$VERSION
PROJECT_DIR="$(pwd)"
SWIFT_PACKAGE_OUTPUT="$PROJECT_DIR/build/ios/SwiftPackages"
XCFRAMEWORKS_DIR="$PROJECT_DIR/build/ios/ReclaimXCFrameworks"

if [ "$(flutter config --list | grep 'enable-swift-package-manager:' | awk '{print $2}')" = "false" ]; then
    echo "Error: Swift Package Manager is disabled. Run: flutter config --enable-swift-package-manager" >&2
    exit 1
fi

flutter pub get
dart run scripts/prepare_ios.dart pre-build

rm -rf "$SWIFT_PACKAGE_OUTPUT"
# Debug is only needed for the App.xcframework simulator slice.
# --no-pub keeps `.ios/` from being regenerated with a Podfile.
flutter build swift-package --platform ios --build-mode debug --build-mode release \
    --no-codesign --no-pub --output="$SWIFT_PACKAGE_OUTPUT"

dart run scripts/prepare_ios.dart post-build

# Archives the generated FlutterPluginRegistrant Swift package, which builds
# every plugin from source, into a dynamic FlutterPluginRegistrant.xcframework.
build_plugin_registrant_xcframework() {
    local package_dir="$SWIFT_PACKAGE_OUTPUT/FlutterNativeIntegration/Release"
    local work_dir="$PROJECT_DIR/build/ios/FlutterPluginRegistrant"
    local xcframework_args=()

    rm -rf "$work_dir"

    local sdk destination archive_path derived_data products framework
    for sdk in iphoneos iphonesimulator; do
        if [ "$sdk" = "iphoneos" ]; then
            destination="generic/platform=iOS"
        else
            destination="generic/platform=iOS Simulator"
        fi
        archive_path="$work_dir/$sdk.xcarchive"
        derived_data="$work_dir/DerivedData-$sdk"

        # BUILD_LIBRARY_FOR_DISTRIBUTION emits a stable Swift interface for
        # FlutterPluginRegistrant. Plugins and their dependencies (such as
        # swift-collections) are linked in statically and their interfaces
        # aren't shipped, so skip verifying them: swift-collections' interface
        # fails verification.
        (cd "$package_dir" && xcodebuild archive \
            -scheme FlutterPluginRegistrant \
            -destination "$destination" \
            -archivePath "$archive_path" \
            -derivedDataPath "$derived_data" \
            SKIP_INSTALL=NO \
            BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
            OTHER_SWIFT_FLAGS='$(inherited) -no-verify-emitted-module-interface')

        products="$derived_data/Build/Intermediates.noindex/ArchiveIntermediates/FlutterPluginRegistrant/BuildProductsPath/Release-$sdk"
        framework="$archive_path/Products/usr/local/lib/FlutterPluginRegistrant.framework"
        if [ ! -d "$framework" ]; then
            echo "Error: $framework not found" >&2
            return 1
        fi

        # Xcode doesn't copy the Swift module into frameworks built from
        # Swift packages.
        mkdir -p "$framework/Modules"
        cp -R "$products/FlutterPluginRegistrant.swiftmodule" "$framework/Modules/"
        rm -f "$framework/Modules/FlutterPluginRegistrant.swiftmodule/"*.package.swiftinterface

        # Plugin resource bundles (privacy manifests, storyboards). Swift
        # packages look them up next to the code that loads them, which is
        # the framework's root. The build products are symlinks into the
        # archive's intermediates, so copy what they point to (-L): a symlink
        # would break once the framework leaves this machine.
        local bundle
        for bundle in "$products"/*.bundle; do
            [ -d "$bundle" ] || continue
            cp -RL "$bundle" "$framework/"
            rm -rf "$framework/$(basename "$bundle")/_CodeSignature"
        done

        xcframework_args+=(-framework "$framework")
        if [ -d "$archive_path/dSYMs/FlutterPluginRegistrant.framework.dSYM" ]; then
            xcframework_args+=(-debug-symbols "$archive_path/dSYMs/FlutterPluginRegistrant.framework.dSYM")
        fi
    done

    rm -rf "$XCFRAMEWORKS_DIR/FlutterPluginRegistrant.xcframework"
    xcodebuild -create-xcframework "${xcframework_args[@]}" \
        -output "$XCFRAMEWORKS_DIR/FlutterPluginRegistrant.xcframework"
}

build_plugin_registrant_xcframework

sign_frameworks_in_directory() {
    local frameworks_dir="$1"

    if [ ! -d "$frameworks_dir" ]; then
        echo "❌ Error: Directory not found at $frameworks_dir"
        return 1
    fi

    echo "📂 Processing frameworks in: $frameworks_dir"

    echo "✍️  Signing frameworks..."

    FRAMEWORK_PATTERN="$frameworks_dir/*.xcframework"

    APPLE_DEVELOPMENT_SIGNING_IDENTITY_ORGANIZATION="Creatoros Inc"

    APPLE_DEVELOPER_SIGNING_CERTIFICATE_ID="$(security find-certificate -a | grep "$APPLE_DEVELOPMENT_SIGNING_IDENTITY_ORGANIZATION" | grep -o '([A-Z0-9]\{10\})' | tr -d '()')"
    if [ -z "$APPLE_DEVELOPER_SIGNING_CERTIFICATE_ID" ]; then
        echo "Error: No Apple Development signing identity found in the keychain with organization $APPLE_DEVELOPMENT_SIGNING_IDENTITY_ORGANIZATION. To check available, try running: security find-certificate -v -p codesigning | grep \"$APPLE_DEVELOPMENT_SIGNING_IDENTITY_ORGANIZATION\""
        exit 1
    fi

    APPLE_DEVELOPMENT_SIGNING_IDENTITY="$(security find-identity -v -p codesigning | grep "$APPLE_DEVELOPER_SIGNING_CERTIFICATE_ID" | head -n 1 | awk '{print $2}')"
    if [ -z "$APPLE_DEVELOPMENT_SIGNING_IDENTITY" ]; then
        echo "Error: No Apple Development signing identity found in the keychain. To check available, try running: security find-identity -v -p codesigning | grep \"Apple Development:\""
        exit 1
    fi

    echo "Using apple development signing identity: $APPLE_DEVELOPMENT_SIGNING_IDENTITY"

    for framework_path in $FRAMEWORK_PATTERN; do
        echo "📦 Processing: $framework_path";
        local framework_name="$(basename "$framework_path")"
        # `--timestamp` asks Apple's timestamp server for every framework; a
        # dropped request fails codesign ("A timestamp was expected but was not
        # found"), so retry a few times before giving up.
        local attempt=1
        until codesign --timestamp -v -f --sign "$APPLE_DEVELOPMENT_SIGNING_IDENTITY" "$framework_path"; do
            if [ "$attempt" -ge 3 ]; then
                echo "Error: codesign failed for $framework_path after $attempt attempts" >&2
                return 1
            fi
            echo "  ⚠️  codesign failed (attempt $attempt), retrying in $((attempt * 5))s..."
            sleep $((attempt * 5))
            attempt=$((attempt + 1))
        done
        echo $(codesign -dv "$framework_path");
        echo $(codesign -vv "$framework_path");
        echo "  ✓ Signed: $framework_name";
    done

    return 0
}

sign_frameworks_in_directory "$XCFRAMEWORKS_DIR"

(cd build/ios && tar -zcvf ReclaimXCFrameworks.tar.gz ReclaimXCFrameworks) # FAST

# Verify the signatures as consumers get them: extracted from the archive on
# another machine. A symlink or file left outside the archive breaks the
# signature, and Xcode then refuses the binary target.
verify_archive() {
    local extracted
    extracted="$(mktemp -d)"
    tar -xzf build/ios/ReclaimXCFrameworks.tar.gz -C "$extracted"
    local xcframework
    local failed=0
    for xcframework in "$extracted"/ReclaimXCFrameworks/*.xcframework; do
        if ! codesign --verify --deep --strict "$xcframework"; then
            echo "Error: the signature of $(basename "$xcframework") doesn't verify in the archive" >&2
            failed=1
        fi
    done
    rm -rf "$extracted"
    return $failed
}

verify_archive
rm -rf $DIST_IOS
mkdir -p $DIST_IOS
mv build/ios/ReclaimXCFrameworks.tar.gz $DIST_IOS
