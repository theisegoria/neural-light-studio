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
