# Shared by the standalone and Xcode archive release workflows.
# The caller provides root, sample and fail. Use only reviewed, named files.
release_files=()
read_release_files() {
    local manifest="$root/script/release-files.txt" relative parent entry matched name_in_list
    [[ -f "$manifest" && ! -L "$manifest" ]] || fail "Missing release file list."
    release_files=()
    while IFS= read -r relative || [[ -n "$relative" ]]; do
        [[ "$relative" =~ ^[A-Za-z0-9_-][A-Za-z0-9_./-]*$ &&
            "/$relative" != */.* && "$relative" != *//* ]] || fail "Invalid release path: $relative"
        parent="$relative"
        while [[ "$parent" == */* ]]; do
            parent="${parent%/*}"
            [[ -d "$root/$parent" && ! -L "$root/$parent" ]] || fail "Unsafe release folder: $parent"
        done
        [[ -f "$root/$relative" && -s "$root/$relative" && ! -L "$root/$relative" ]] ||
            fail "Missing or unsafe public file: $relative"
        release_files+=("$relative")
    done < "$manifest"
    for entry in "$sample" LICENSE NOTICE THIRD_PARTY_NOTICES.md README.md docs/Benchmarks.md; do
        grep -Fxq "$entry" "$manifest" || fail "Missing required release entry: $entry"
    done
    # Xcode copies Runtime as a folder, including untracked files. Check hidden
    # names as well as visible entries before the application can be uploaded.
    for entry in "$root"/Runtime/* "$root"/Runtime/.[!.]* "$root"/Runtime/..?*; do
        if [[ ! -e "$entry" && ! -L "$entry" ]]; then continue; fi
        relative="${entry#"$root"/}"
        matched=false
        for name_in_list in "${release_files[@]}"; do
            if [[ "$name_in_list" = "$relative" ]]; then matched=true; break; fi
        done
        [[ "$matched" = true && -f "$entry" && ! -L "$entry" ]] || fail "Unexpected Runtime entry: $relative"
    done
}
stage_release_files() {
    local target="$1" relative mode
    for relative in "${release_files[@]}"; do
        mode=644
        if [[ "$relative" == *.sh ]]; then mode=755; fi
        mkdir -p "$target/$(dirname "$relative")"
        install -m "$mode" "$root/$relative" "$target/$relative"
    done
}
verify_bundled_runtime() {
    local app_path="$1" target="$2" embedded
    embedded="$app_path/Contents/Resources/Runtime"
    [[ -d "$embedded" && ! -L "$embedded" && -d "$target/Runtime" ]] || fail "Missing bundled Runtime."
    [[ -z "$(find "$embedded" ! -type f ! -type d -print -quit)" ]] || fail "Unexpected link or special file in bundled Runtime."
    diff -qr "$target/Runtime" "$embedded" || fail "Bundled Runtime differs from published sources."
}

# Studio.swift holds the only typed version. The app takes its version from the
# Xcode project, so all of them must agree before anything is built.
release_version() {
    local typed declared file
    typed="$(metadata version)"
    [[ "$typed" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Expected a three-part Studio.version."
    [[ "$(plutil -extract CFBundleShortVersionString raw "$root/App/Info.plist")" = '$(MARKETING_VERSION)' ]] ||
        fail "App/Info.plist must take its version from the project."
    for file in project.yml "$scheme.xcodeproj/project.pbxproj"; do
        declared="$(sed -nE 's/^[[:space:]]*MARKETING_VERSION(:| =) "?([^";]+)"?;?$/\2/p' "$root/$file" | sort -u | paste -sd " " -)"
        [[ "$declared" = "$typed" ]] || fail "$file has version ${declared:-none}, but Studio.version is $typed."
    done
    printf '%s\n' "$typed"
}

# git archive expands the second field. Never pick up a parent repository or
# use the URL of a developer's fork when packaging a downloaded source tree.
release_revision() {
    local list="$root/script/release-links.txt" revision
    [[ -s "$list" && ! -L "$list" ]] || fail "Missing release link list."
    read -r _ revision < "$list"
    if [[ -e "$root/.git" ]]; then
        revision="$(git -C "$root" rev-parse --verify HEAD)" || fail "Cannot identify release revision."
    elif [[ "$revision" = '$Format:%H$' ]]; then
        return 0
    fi
    [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || fail "Invalid release revision."
    printf '%s\n' "$revision"
}

# Only adjust reviewed Markdown destinations after staging the original files.
# Each row gives the staged guide and the source path from the repository root.
pin_release_links() {
    local stage="$1" revision="$2" project doc path kind relative
    if [[ -z "$revision" ]]; then
        printf 'Source revision unavailable. Keeping checkout links relative.\n' >&2
        return 0
    fi
    [[ "$revision" =~ ^[0-9a-f]{40}$ ]] || fail "Invalid link revision."
    [[ -d "$stage" && ! "$stage" -ef "$root" && ! -L "$stage/docs" ]] || fail "Expected a separate release folder."
    {
        read -r project _
        [[ "$project" =~ ^[a-z0-9-]+$ ]] || fail "Invalid public project name."
        while read -r doc path; do
            [[ "$doc" =~ ^(docs/)?[A-Za-z0-9_-][A-Za-z0-9_.-]*\.md$ &&
                -f "$stage/$doc" && ! -L "$stage/$doc" ]] &&
                grep -Fxq "$doc" "$root/script/release-files.txt" || fail "Invalid staged guide: $doc"
            [[ "$path" =~ ^[A-Za-z0-9_-][A-Za-z0-9_./-]*$ && "/$path" != */.* &&
                "$path" != *//* ]] || fail "Invalid source link: $path"
            if [[ -e "$stage/$path" ]]; then continue; fi
            if [[ -d "$root/$path" ]]; then kind=tree
            elif [[ -f "$root/$path" ]]; then kind=blob
            else fail "Missing source link: $path"; fi
            if [[ -e "$root/.git" ]]; then
                [[ "$(git -C "$root" cat-file -t "$revision:$path")" = "$kind" ]] ||
                    fail "Source link unavailable at $revision: $path"
            fi
            relative="$path"
            if [[ "$doc" = docs/* ]]; then relative="../$path"; fi
            # Escape literal dots. A closing parenthesis or fragment must follow.
            sed -i '' -E "s@]\\(${relative//./\\.}([#)])@](https://github.com/theisegoria/$project/$kind/$revision/$path\\1@g" "$stage/$doc"
        done
    } < "$root/script/release-links.txt"
}
