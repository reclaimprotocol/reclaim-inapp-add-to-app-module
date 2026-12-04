#!/usr/bin/env bash

set -ex;

export VERSION=$(grep '^version:' pubspec.yaml | sed -e 's/version: //')

mkdir -p inapp-sdks;

cd inapp-sdks;

export WORK_DIR="$(pwd)";

export IOS_CLONE_DIR="$WORK_DIR/build/ios-sdk";

if [[ -z "$PACKAGE_CLONE_USER" ]]; then
    git clone git@github.com:reclaimprotocol/reclaim-inapp-ios-sdk.git $IOS_CLONE_DIR;
else
    git clone https://$PACKAGE_CLONE_USER:$PACKAGE_CLONE_PASSWD@github.com/reclaimprotocol/reclaim-inapp-ios-sdk.git $IOS_CLONE_DIR;
fi

# Incase you wish to switch to a branch, uncomment and change this line.
# (cd $IOS_CLONE_DIR; git checkout main;);

rm $IOS_CLONE_DIR/Sources/ReclaimInAppSdk/Messages.swift;
cp ../generated/ios/Sources/ReclaimInAppSdk/Messages.swift $IOS_CLONE_DIR/Sources/ReclaimInAppSdk/Messages.swift;

cd $IOS_CLONE_DIR;

DEFAULT_CHANGELOG="## $VERSION

* Updates inapp module dependency to $VERSION
"

EFFECTIVE_CHANGELOG="${NEXT_CHANGELOG:-$DEFAULT_CHANGELOG}"

# copy current changelog.md
cat CHANGELOG.md > temp;
# enter new changes
echo "$EFFECTIVE_CHANGELOG" > CHANGELOG.md
# append old changelog
cat temp >> CHANGELOG.md;
# remove copy
rm temp;

echo $VERSION > Sources/ReclaimInAppSdk/Resources/InAppSdk.version;

# The iOS SDK is distributed only with Swift Package Manager. CocoaPods trunk
# is read-only, so no podspec is published.
sed -i '' "s/RECLAIM_SDK_VERSION=\".*\"/RECLAIM_SDK_VERSION=\"$VERSION\"/" ./Scripts/download_frameworks.sh;
sed -i '' "s/.package(url: \"https:\/\/github.com\/reclaimprotocol\/reclaim-inapp-ios-sdk.git\", from: \".*\")/.package(url: \"https:\/\/github.com\/reclaimprotocol\/reclaim-inapp-ios-sdk.git\", from: \"$VERSION\")/" ./README.md;
sed -i '' "s/Currently the latest version is \`.*\`/Currently the latest version is \`$VERSION\`/" ./README.md;

echo "RECLAIM_APP_ID = ${RECLAIM_CONSUMER_APP_ID}
RECLAIM_APP_SECRET = ${RECLAIM_CONSUMER_APP_SECRET}
RECLAIM_PROVIDER_ID = example
" > Examples/SwiftUIExample/BaseConfig.xcconfig;

./Scripts/prepare.sh
cat Devel/Package.swift.prod > Package.swift

IOS_DISTRIBUTION_FILES=$IOS_CLONE_DIR/Build/$VERSION

echo "Upload $IOS_DISTRIBUTION_FILES to S3 bucket, make sure $VERSION/ directory exists, and $VERSION/ should have the files and not $VERSION/"

set +x
while true; do
    read -r -p "Please upload the files in $IOS_DISTRIBUTION_FILES to the ios repository. Have you uploaded them? (y/n): " yn
    case $yn in
        [Yy]* ) echo "Confirmed. Exiting."; break;;
        [Nn]* ) echo "Please upload the files before continuing.";;
        * ) echo "Please answer yes or no.";;
    esac
done
set -x

# Ensuring correct package manifest
cat Devel/Package.swift.prod > Package.swift

# COMMIT, TAG, PUSH
# Swift Package Manager resolves versions from git tags, so pushing the tag
# publishes the release.
echo "Test, then publish with: git tag -a $VERSION -m $VERSION; git push; git push --tags"

set +x
while true; do
    read -r -p "Please test $VERSION and then comeback. Have you tested? (y/n): " yn
    case $yn in
        [Yy]* ) echo "Confirmed. Exiting."; break;;
        [Nn]* ) echo "Please test package before continuing.";;
        * ) echo "Please answer yes or no.";;
    esac
done
set -x

echo "Now run: git tag -a $VERSION -m $VERSION; git push; git push --tags"

cd $WORK_DIR;