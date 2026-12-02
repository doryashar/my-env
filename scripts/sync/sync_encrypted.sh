#!/bin/bash
set -euo pipefail
# Decrypted tree, hash files and temp dirs must never be group/world readable
umask 077
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ENV_DIR="$(cd "$(dirname "$SCRIPT_DIR")/.." && pwd)"
source "$ENV_DIR/functions/common_funcs"

# Add GitHub's host keys once: ~/.ssh is the decrypted tree, and every change
# there counts as a local change at the next comparison.
if [[ -d "$HOME/.ssh" ]] && ! ssh-keygen -F github.com -f "$HOME/.ssh/known_hosts" >/dev/null 2>&1; then
    ssh-keyscan github.com 2>/dev/null >> "$HOME/.ssh/known_hosts" || true
fi

# Load configuration (including BW_EMAIL).
# repo.conf sets ENV_DIR for interactive shells; preserve the value
# derived from this script's location.
if [[ -f "$ENV_DIR/config/repo.conf" ]]; then
    _DERIVED_ENV_DIR="$ENV_DIR"
    source "$ENV_DIR/config/repo.conf"
    ENV_DIR="$_DERIVED_ENV_DIR"
    unset _DERIVED_ENV_DIR
fi

# Configuration variables
REMOTE_REPO="${PRIVATE_URL:-git@github.com:doryashar/encrypted.git}"
LOCAL_REPO_PATH="$ENV_DIR/var/private_encrypted"
DECRYPTED_DIR="$ENV_DIR/var/private"
LOCAL_HASH_FILE="$ENV_DIR/var/local_hashes"
TEMP_DIR="$ENV_DIR/var/private_encrypted-sync-temp"
# IDENTITY_FILE="$ENV_DIR/var/private/age-key"
RECIPIENTS_FILE="$ENV_DIR/var/private/age-recipients"

# Editor/backup debris that must never leave the decrypted tree.
# Applied consistently to hashing, change detection and encryption.
DEBRIS_PREDICATE=( \( -name '*~' -o -name '#*#' -o -name '*.bak' -o -name '*.bak-*' \) )

_AGE_IDENTITY_FILE=""
_cleanup_age_identity() {
  if [[ -n "$_AGE_IDENTITY_FILE" ]]; then
    rm -f "$_AGE_IDENTITY_FILE"
    _AGE_IDENTITY_FILE=""
  fi
}
# age-identity cleanup is invoked from cleanup() at EXIT (see below).
# Only one EXIT trap is allowed per shell; cleanup() chains both.
# (Do NOT add a second `trap … EXIT` here — it would replace cleanup.)

# Write AGE_SECRET to a private identity file, once. Call it as a plain
# command, never inside $(...): the assignment would be lost with the
# subshell, and cleanup would never find (or remove) the file.
ensure_age_identity() {
  if [[ -n "$_AGE_IDENTITY_FILE" ]]; then
    return 0
  fi
  _AGE_IDENTITY_FILE=$(mktemp)
  chmod 600 "$_AGE_IDENTITY_FILE"
  printf '%s\n' "$AGE_SECRET" > "$_AGE_IDENTITY_FILE"
}

# Ensure age encryption tool is installed
#
# Attempts to install age using the system's package manager if not found.
#
# Returns:
#   0 - Age is installed
#   1 - Failed to install age
#
# Side Effects:
#   - May invoke sudo to install packages
ensure_age_installed() {
  local age_bin=""
  
  if command_exists age; then
    age_bin=$(command -v age)
    if "$age_bin" --version &>/dev/null; then
      log_debug "age encryption tool is installed and working: $age_bin"
      return 0
    else
      warning "age binary exists but cannot be executed (wrong architecture?): $age_bin"
      warning "Removing broken age binary..."
      rm -f "$age_bin"
    fi
  fi
  
  for bin_path in "$ENV_DIR/bin/age" "$HOME/.local/bin/age" "/usr/local/bin/age"; do
    if [[ -f "$bin_path" ]]; then
      if ! "$bin_path" --version &>/dev/null; then
        warning "Removing broken age binary: $bin_path"
        rm -f "$bin_path"
      fi
    fi
  done
  
  warning "age encryption tool not found or broken. Attempting to install..."
  
  if command_exists apt-get; then
    sudo apt-get update && sudo apt-get install -y age
  elif command_exists brew; then
    brew install age
  elif command_exists dnf; then
    sudo dnf install -y age
  elif command_exists yum; then
    sudo yum install -y age
  elif command_exists pacman; then
    sudo pacman -S age
  else
    error "Could not automatically install age. Please install it manually."
    error "Visit: https://github.com/FiloSottile/age#installation"
    exit 1
  fi
  
  if command_exists age && age --version &>/dev/null; then
    log_debug "age encryption tool installed successfully"
    return 0
  else
    error "age installation completed but binary still not working"
    return 1
  fi
}

# Encrypt a file or directory using age
#
# Args:
#   $1 - Source file or directory path
#   $2 - Destination encrypted file path (.age extension)
#
# Returns:
#   0 - Success
#   Non-zero on encryption failure
#
# Side Effects:
#   - Creates encrypted file at destination
#   - Directories are tar'd before encryption
encrypt_file() {
  local source="$1"
  local dest="$2"
  
  if [[ -d "$source" ]]; then
    # Directory encryption - tar first, then encrypt
    tar -cf - -C "$(dirname "$source")" "$(basename "$source")" | age -R "$RECIPIENTS_FILE" > "$dest"
  else
    # File encryption
    age -R "$RECIPIENTS_FILE" -o "$dest" "$source"
  fi
}

# Decrypt a file or directory using age
#
# Args:
#   $1 - Source encrypted file path (.age)
#   $2 - Destination path for decrypted content
#
# Returns:
#   0 - Success
#   Non-zero on decryption failure
#
# Side Effects:
#   - Creates destination directory if needed
#   - Extracts tar archives if source is a directory
#   - Creates unique temp file during decryption
decrypt_file() {
  local source="$1"
  local dest="$2"
  local temp_file
  local identity_file
  temp_file=$(mktemp "${TEMP_DIR}/decrypted_temp.XXXXXX")
  ensure_age_identity
  identity_file="$_AGE_IDENTITY_FILE"

  # Create destination directory if it doesn't exist
  mkdir -p "$(dirname "$dest")"

  # Decrypt the file
  age -d -i "$identity_file" -o "$temp_file" "$source"

  # Check if it's a tar archive (directory)
  if tar -tf "$temp_file" &> /dev/null; then
    # Extract the tar archive
    mkdir -p "$dest"
    tar -xf "$temp_file" -C "$dest"
  else
    # It's a regular file
    mv "$temp_file" "$dest"
  fi

  # Clean up temp file
  rm -f "$temp_file"
}

# Encrypt all files in a directory recursively
#
# Args:
#   $1 - Source directory path
#   $2 - Destination directory path
#
# Returns:
#   0 - Success
#
# Side Effects:
#   - Creates .age files for each file in source
#   - Skips hidden files (starting with .)
encrypt_recursive() {
  local source_dir="$1"
  local dest_dir="$2"
  
  mkdir -p "$dest_dir"
  
  find "$source_dir" -type f -not -path "*/\.*" -not "${DEBRIS_PREDICATE[@]}" | while read -r file; do
    rel_path="${file#$source_dir/}"
    dest_file="$dest_dir/$rel_path.age"
    mkdir -p "$(dirname "$dest_file")"
    encrypt_file "$file" "$dest_file"
    log_debug "Encrypted: $rel_path"
  done
}

# Decrypt all .age files in a directory recursively
#
# Args:
#   $1 - Source directory with .age files
#   $2 - Destination directory path
#
# Returns:
#   0 - Success
#
# Side Effects:
#   - Removes .age extension from decrypted files
#   - Creates destination directory structure
decrypt_recursive() {
  local source_dir="$1"
  local dest_dir="$2"
  
  mkdir -p "$dest_dir"
  
  # The loop runs in this shell, not in a pipeline: ensure_age_identity
  # must set _AGE_IDENTITY_FILE in the shell whose cleanup removes it.
  while read -r file; do
    rel_path="${file#$source_dir/}"
    rel_path="${rel_path%.age}"  # Remove .age extension
    dest_file="$dest_dir/$rel_path"
    mkdir -p "$(dirname "$dest_file")"
    decrypt_file "$file" "$dest_file"
    info "Decrypted: $rel_path"
  done < <(find "$source_dir" -type f -name "*.age")
}

# Generate hash file for directory contents
#
# Args:
#   $1 - Directory path to hash
#   $2 - Output hash file path
#
# Returns:
#   0 - Success
#
# Side Effects:
#   - Creates hash file with content-only, relative-path SHA256 hashes
hashit() {
  dir="$1"
  temp_hash_file="$2"
  # Content-only, relative-path hashes: perms/mtime would flag no-op
  # changes (touch/chmod) and absolute paths break when ENV_DIR moves.
  (cd "$dir" && find . -type f -not -path "*/.*" -not "${DEBRIS_PREDICATE[@]}" -print0 \
    | sort -z | xargs -0 -r sha256sum) > "$temp_hash_file"
}

# Check if files in directory have changed since last hash
#
# Args:
#   $1 - Directory path to check
#   $2 - Previous hash file path
#
# Returns:
#   0 - No changes detected
#   1 - Changes detected or no previous hash exists
#
# Side Effects:
#   - Creates temp hash file for comparison
has_changed() {
  local dir="$1"
  local hash_file="$2"
  local temp_hash_file="$TEMP_DIR/temp_hashes"
  
  hashit "$dir" "$temp_hash_file"
  
  if [[ ! -f "$hash_file" ]]; then
    info "No previous hash file found. Assuming change."
    return 1  # Indicates change (no previous hash)
  fi

  if diff -q "$hash_file" "$temp_hash_file" > /dev/null; then
    return 0  # No change
  else
    # mv "$temp_hash_file" "$hash_file"
    return 1  # Changed
  fi
}

# Merge changes between remote and local directories
#
# Args:
#   $1 - Remote directory path
#   $2 - Local directory path
#   $3 - Output merged directory path
#
# Returns:
#   0 - Success
#
# Side Effects:
#   - Creates merged directory with combined changes
#   - May launch interactive merge tool for conflicts
#   - Saves base versions for future merges
merge_changes() {
  local remote_dir="$1"
  local local_dir="$2"
  local merged_dir="$3"
  local base_dir="$TEMP_DIR/base_files"
  local conflicts_detected=0
  local conflict_files=""
  
  # Check for merge tools
  MERGE_TOOL=""
  for tool in meld kdiff3 vimdiff diffuse tkdiff xxdiff; do
    if command_exists "$tool"; then
      MERGE_TOOL="$tool"
      break
    fi
  done
  
  # Create directories
  mkdir -p "$merged_dir"
  mkdir -p "$base_dir"
  
  # Find all unique files across both directories
  all_files=$(find "$remote_dir" "$local_dir" -type f | sed "s|^$remote_dir/||;s|^$local_dir/||" | sort | uniq)
  
  for rel_path in $all_files; do
    remote_file="$remote_dir/$rel_path"
    local_file="$local_dir/$rel_path"
    merged_file="$merged_dir/$rel_path"
    base_file="$base_dir/$rel_path"
    
    # Ensure directory exists
    mkdir -p "$(dirname "$merged_file")"
    
    # Case 1: File exists only in remote
    if [[ ! -f "$local_file" ]] && [[ -f "$remote_file" ]]; then
      cp "$remote_file" "$merged_file"
      info "Added remote-only file: $rel_path"
      continue
    fi
    
    # Case 2: File exists only in local
    if [[ -f "$local_file" ]] && [[ ! -f "$remote_file" ]]; then
      cp "$local_file" "$merged_file"
      info "Kept local-only file: $rel_path"
      continue
    fi
    
    # Case 3: File exists in both places
    if [[ -f "$local_file" ]] && [[ -f "$remote_file" ]]; then
      if cmp -s "$local_file" "$remote_file"; then
        # Files are identical
        cp "$local_file" "$merged_file"
        info "Files identical: $rel_path"
      else
        # Files differ - need merge
        if [[ -f "$base_file" ]]; then
          # We have a base version for three-way merge.
          # NB: must run inside `if` — a plain `git merge-file` that
          # exits 1 (conflict) would kill the script under set -e
          # before the deferred $? check could run.
          if git merge-file -p "$local_file" "$base_file" "$remote_file" > "$merged_file"; then
            info "Successfully merged: $rel_path"
          else
            info "Merge conflict in: $rel_path"
            conflicts_detected=1
            conflict_files="$conflict_files $rel_path"
          fi
        else
          # No base version, attempt merge but likely will have conflicts
          if git merge-file -p "$local_file" /dev/null "$remote_file" > "$merged_file"; then
            info "Successfully merged: $rel_path"
          else
            info "Merge conflict in: $rel_path (no base version)"
            conflicts_detected=1
            conflict_files="$conflict_files $rel_path"
          fi
        fi
      fi
    fi
  done
  
  # Handle conflicts with interactive merge tool if available
  if [[ $conflicts_detected -eq 1 ]]; then
    info "Conflicts detected in the following files:"
    for file in $conflict_files; do
      info "  - $file"
    done
    
    if [[ -n "$MERGE_TOOL" ]]; then
      info "Using $MERGE_TOOL for interactive conflict resolution."
      info "Please resolve conflicts in each file when the merge tool opens."
      
      for file in $conflict_files; do
        local_file="$local_dir/$file"
        remote_file="$remote_dir/$file"
        merged_file="$merged_dir/$file"
        base_file="$base_dir/$file"
        
        if [[ -f "$base_file" ]]; then
          # Three-way merge
          "$MERGE_TOOL" "$local_file" "$base_file" "$remote_file" "$merged_file"
        else
          # Two-way merge
          "$MERGE_TOOL" "$local_file" "$remote_file" "$merged_file"
        fi
        
        if [[ $? -ne 0 ]]; then
          info "Warning: Merge tool exited with an error for $file"
        fi
      done
    else
      info "No graphical merge tool found. Conflicts are marked in the files with"
      info "<<<<<<< LOCAL VERSION, =======, and >>>>>>> REMOTE VERSION markers."
      info "Please edit the following files manually to resolve conflicts:"
      for file in $conflict_files; do
        info "  - $merged_dir/$file"
      done
      info "Press Enter when you have resolved all conflicts, or Ctrl+C to abort."
      read -r
    fi
  fi
  
  # Validate merged files
  info "Validating merged files..."
  validation_errors=0
  
  for file in $conflict_files; do
    merged_file="$merged_dir/$file"
    if grep -q "<<<<<<< \|=======\|>>>>>>> " "$merged_file"; then
      info "Error: Conflict markers still present in $file"
      validation_errors=1
    fi
  done
  
  if [[ $validation_errors -eq 1 ]]; then
    info "Please resolve all conflicts before continuing."
    info "Press Enter to retry validation, or Ctrl+C to abort."
    read -r
    # Recursive call to validate again
    validate_merged_files "$conflict_files" "$merged_dir"
  else
    info "All conflicts resolved successfully."
  fi
  
  # Save current versions as base for future merges
  for rel_path in $all_files; do
    merged_file="$merged_dir/$rel_path"
    base_file="$base_dir/$rel_path"
    
    if [[ -f "$merged_file" ]]; then
      mkdir -p "$(dirname "$base_file")"
      cp "$merged_file" "$base_file"
    fi
  done
  
  info "Merge completed and validated."
  info "Merged files are in: $merged_dir"
}

# Validate that conflict markers were removed from merged files
#
# Args:
#   $1 - Space-separated list of files to validate
#   $2 - Merged directory path
#
# Returns:
#   0 - All conflicts resolved
#   1 - Conflicts still present (recursive)
#
# Side Effects:
#   - Prompts user to retry if conflicts remain
#   - Recursive calls itself until validation passes
validate_merged_files() {
  local conflict_files="$1"
  local merged_dir="$2"
  local validation_errors=0
  
  for file in $conflict_files; do
    merged_file="$merged_dir/$file"
    if grep -q "<<<<<<< \|=======\|>>>>>>> " "$merged_file"; then
      info "Error: Conflict markers still present in $file"
      validation_errors=1
    fi
  done
  
  if [[ $validation_errors -eq 1 ]]; then
    info "Please resolve all conflicts before continuing."
    info "Press Enter to retry validation, or Ctrl+C to abort."
    read -r
    # Recursive call to validate again
    validate_merged_files "$conflict_files" "$merged_dir"
  else
    info "All conflicts resolved successfully."
  fi
}

# Prompt user for Bitwarden password
#
# Returns:
#   0 - Success
#   1 - Empty password provided (exits)
#
# Side Effects:
#   - Sets BW_PASSWORD environment variable
#   - Exits if password is empty
get_bw_password() {
    if ! can_ask; then
        error "Bitwarden master password is required and there is no terminal to ask for it"
        exit 1
    fi
    if [[ -t 0 ]]; then
        read -s -p "Enter your BitWarden password: " BW_PASSWORD || BW_PASSWORD=""
    else
        echo -n "Enter your BitWarden password: "
        read -s BW_PASSWORD </dev/tty || BW_PASSWORD=""
    fi
    echo
    if [[ -z "$BW_PASSWORD" ]]; then
        error "Bitwarden master password is required"
        exit 1
    fi
    export BW_PASSWORD
}

# Retrieve AGE_SECRET using fallback chain
#
# Checks in order:
#   1. AGE_SECRET environment variable
#   2. ~/.config/age/secret file
#   3. Bitwarden (if BW_SESSION available)
#   4. Interactive prompt (if TTY available)
#
# Returns:
#   0 - Success (AGE_SECRET is set)
#   1 - Failed to get AGE_SECRET
#
# Side Effects:
#   - Sets AGE_SECRET environment variable
get_age_secret() {
    if [[ -n "${AGE_SECRET:-}" ]]; then
        log_debug "Using AGE_SECRET from environment"
        return 0
    fi

    local secret_file="$HOME/.config/age/secret"
    if [[ -f "$secret_file" ]]; then
        export AGE_SECRET=$(cat "$secret_file")
        log_debug "Using AGE_SECRET from $secret_file"
        return 0
    fi

    if [[ -n "${BW_SESSION:-}" ]] && command_exists bw; then
        local secret
        secret=$(bw_get_secret AGE_SECRET 2>/dev/null || echo "")
        if [[ -n "$secret" ]]; then
            export AGE_SECRET="$secret"
            log_debug "Using AGE_SECRET from Bitwarden"
            return 0
        fi
    fi

    if can_ask; then
        echo -n "Enter AGE_SECRET (encryption key): "
        if [[ -t 0 ]]; then
            read -rs AGE_SECRET || AGE_SECRET=""
        else
            read -rs AGE_SECRET </dev/tty || AGE_SECRET=""
        fi
        echo
        if [[ -n "$AGE_SECRET" ]]; then
            export AGE_SECRET
            log_debug "Using AGE_SECRET from manual input"
            return 0
        fi
    fi

    return 1
}

# Authenticate with Bitwarden and retrieve secret keys
#
# Returns:
#   0 - Success
#   1 - Authentication failed (exits)
#
# Side Effects:
#   - Sets BW_SESSION environment variable
#   - Sets GITHUB_SSH_PRIVATE_KEY environment variable
#   - Sets AGE_SECRET environment variable
#   - May call get_bw_password() if session is locked
get_secret_keys() {
    if get_age_secret; then
        log_debug "AGE_SECRET obtained via fallback chain"
    else
        if [[ "${BW_AUTH_STATUS:-}" == "skipped" ]]; then
            log_debug "Bitwarden skipped in parent process"
            return 1
        fi

        if [[ "${BW_AUTH_STATUS:-}" == "failed" ]]; then
            log_debug "Bitwarden auth failed in parent process"
            return 1
        fi

        if [[ -n "${BW_SESSION:-}" ]] && bw get status &>/dev/null; then
            log_debug "Using existing BW_SESSION from parent process"
        else
            if [[ -z "${BW_EMAIL:-}" ]]; then
                warning "BW_EMAIL environment variable not set. Please add it to config/repo.conf"
                echo ""
                echo "Would you like to continue without Bitwarden?"
                if prompt_yn "Skip Bitwarden? (y/n) "; then
                    return 1
                fi
                return 1
            fi
            
            BW_STATUS=$(bw status --raw)
            if [[ $BW_STATUS == *"unauthenticated"* ]]; then
                if [[ -n "${BW_CLIENTID:-}" ]] && [[ -n "${BW_CLIENTSECRET:-}" ]]; then
                    info "Logging in to Bitwarden with OAuth2..."
                    bw login --apikey --raw > /dev/null 2>&1 || {
                        warning "OAuth2 login failed"
                    }
                else
                    warning "BW_CLIENTID and BW_CLIENTSECRET not set"
                    echo ""
                    echo "Would you like to login to Bitwarden manually?"
                    if prompt_yn "Login to Bitwarden? (y/n) "; then
                        if bw login; then
                            info "Logged in to Bitwarden"
                        else
                            warning "Bitwarden login failed"
                            return 1
                        fi
                    else
                        info "Continuing without Bitwarden..."
                        return 1
                    fi
                fi
            fi

            BW_STATUS=$(bw status --raw)
            if [[ -z "${BW_SESSION:-}" ]] && [[ $BW_STATUS == *"locked"* ]]; then
                if [[ -z "${BW_PASSWORD:-}" ]]; then
                    get_bw_password
                fi
                export BW_SESSION=$(bw unlock --passwordenv BW_PASSWORD --raw)
                if [[ -z "${BW_SESSION:-}" ]]; then
                    warning "Failed to unlock Bitwarden vault"
                    return 1
                fi
                info "Vault unlocked successfully!"
            else
                log_debug "Using existing BitWarden session."
            fi
        fi

        if ! get_age_secret; then
            warning "Could not retrieve AGE_SECRET"
            return 1
        fi
    fi

    if [[ -n "${BW_SESSION:-}" ]] && command_exists bw; then
        export GITHUB_SSH_PRIVATE_KEY=${GITHUB_SSH_PRIVATE_KEY:-$(bw_get_secret GITHUB_API_KEY 2>/dev/null || echo "")}
    fi

    return 0
}

# Verify a repository was successfully cloned
#
# Args:
#   $1 - Target directory path
#
# Returns:
#   0 - Repository has valid .git directory
#   1 - Not a valid git repository
verify_repo_cloned() {
    local target_dir="$1"
    [[ -d "$target_dir/.git" ]] && [[ -f "$target_dir/.git/HEAD" ]]
}

# Verify a file is valid gzip format
#
# Args:
#   $1 - File path to verify
#
# Returns:
#   0 - File exists and is gzip format
#   1 - File doesn't exist or isn't gzip
verify_gzip_file() {
    local file="$1"
    [[ -f "$file" ]] && file "$file" 2>/dev/null | grep -q "gzip"
}

# Clone private repository using available authentication method
#
# Tries in order:
#   1. gh CLI (if authenticated)
#   2. GitHub token via curl tarball
#   3. SSH key via git clone
#
# Args:
#   $1 - Target directory path
#   $2 - Repository URL
#
# Returns:
#   0 - Success
#   1 - All methods failed
#
# Side Effects:
#   - Creates target directory
#   - Clones repository content
clone_private_repo() {
    local target_dir="$1"
    local repo_url="$2"
    local owner_repo
    
    owner_repo=$(echo "$repo_url" | sed -E 's|.*github.com[:/]([^/]+/[^/]+).*|\1|; s|\.git$||')
    
    if [[ -d "$target_dir/.git" ]]; then
        log_debug "Repository already cloned at $target_dir"
        return 0
    fi
    
    mkdir -p "$target_dir"
    
    if command_exists gh && gh auth status &>/dev/null; then
        info "Cloning private repo via gh CLI..."
        if gh repo clone "$owner_repo" "$target_dir" 2>/dev/null; then
            if verify_repo_cloned "$target_dir"; then
                info "Successfully cloned via gh CLI"
                return 0
            fi
        fi
        warning "gh clone failed, trying next method..."
        rm -rf "$target_dir"
        mkdir -p "$target_dir"
    fi
    
    if [[ -n "${GITHUB_SSH_PRIVATE_KEY:-}" ]]; then
        info "Cloning private repo via GitHub token..."
        local temp_gz http_code
        temp_gz=$(mktemp)
        
        http_code=$(curl -fsSL -w "%{http_code}" -o "$temp_gz" \
            -H "Authorization: token $GITHUB_SSH_PRIVATE_KEY" \
            -L "https://api.github.com/repos/$owner_repo/tarball" 2>/dev/null || echo "000")
        
        if [[ "$http_code" == "200" ]] && verify_gzip_file "$temp_gz"; then
            if tar xzf "$temp_gz" -C "$target_dir" --strip-components=1 2>/dev/null; then
                rm -f "$temp_gz"
                cd "$target_dir" && git init -q && git remote add origin "$repo_url" 2>/dev/null
                if verify_repo_cloned "$target_dir"; then
                    info "Successfully cloned via token"
                    cd - > /dev/null
                    return 0
                fi
            fi
        fi
        
        rm -f "$temp_gz"
        warning "Token clone failed (HTTP $http_code), trying next method..."
        rm -rf "$target_dir"
        mkdir -p "$target_dir"
    fi
    
    if [[ -f ~/.ssh/id_rsa ]] || [[ -f ~/.ssh/id_ed25519 ]]; then
        info "Cloning private repo via SSH..."
        if git clone "$repo_url" "$target_dir" 2>/dev/null; then
            if verify_repo_cloned "$target_dir"; then
                info "Successfully cloned via SSH"
                return 0
            fi
        fi
        warning "SSH clone failed"
        rm -rf "$target_dir"
    fi
    
    rm -rf "$target_dir"
    return 1
}

# Display changed files and allow viewing diffs
#
# Args:
#   $1 - Type of changes: "remote" or "local"
#   $2 - Optional: temp directory with remote decrypted files (for remote changes)
#
# Returns:
#   0 - User confirmed to proceed
#   1 - User chose to abort
#
# Side Effects:
#   - Displays changed files
#   - Allows user to view diffs interactively
show_changed_files_and_confirm() {
    local change_type="$1"
    local remote_temp_dir="${2:-}"
    local changed_files=()
    local file_index=1

    if [[ "$change_type" == "remote" ]]; then
        title "Remote Changes Detected"
        echo ""
        info "The following files have changed remotely:"
        echo ""

        cd "$LOCAL_REPO_PATH" || exit 1
        while IFS= read -r file; do
            [[ -z "$file" ]] && continue
            base_name="${file%.age}"
            changed_files+=("$base_name")
            echo "  [$file_index] $base_name"
            ((file_index++))
        done < <(git diff --name-only HEAD @{upstream} 2>/dev/null)

    elif [[ "$change_type" == "local" ]]; then
        title "Local Changes Detected"
        echo ""
        info "The following files have changed locally:"
        echo ""

        local temp_hash_file="$TEMP_DIR/temp_hashes_local"
        hashit "$DECRYPTED_DIR" "$temp_hash_file"

        while IFS= read -r local_file; do
            [[ -z "$local_file" ]] && continue
            changed_files+=("$local_file")
            echo "  [$file_index] $local_file"
            ((file_index++))
        done < <(diff "$LOCAL_HASH_FILE" "$temp_hash_file" 2>/dev/null | grep "^>" | awk '{for (i=3; i<=NF; i++) printf $i " "; print ""}' | sed 's/ $//')
    fi

    if [[ ${#changed_files[@]} -eq 0 ]]; then
        echo "  No specific file changes detected."
        return 0
    fi

    echo ""
    echo "Options:"
    echo "  [1-${#changed_files[@]}] - View diff for specific file"
    echo "  [a]             - View all diffs"
    echo "  [y]             - Proceed with sync"
    echo "  [n]             - Cancel sync"
    echo ""
    prompt "Choose an option: " choice

    case "$choice" in
        [yY])
            echo ""
            return 0
            ;;
        [nN])
            echo ""
            info "Sync cancelled by user."
            exit 0
            ;;
        [aA])
            echo ""
            if [[ "$change_type" == "remote" ]]; then
                for file in "${changed_files[@]}"; do
                    show_file_diff "$file" "remote"
                done
            else
                for file in "${changed_files[@]}"; do
                    show_file_diff "$file" "local"
                done
            fi
            ;;
        *)
            if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le ${#changed_files[@]} ]; then
                local selected_file="${changed_files[$((choice-1))]}"
                show_file_diff "$selected_file" "$change_type"
            else
                error "Invalid option. Please try again."
                show_changed_files_and_confirm "$change_type" "$remote_temp_dir"
                return $?
            fi
            ;;
    esac

    echo ""
    if prompt_yn "Do you want to proceed with the sync? (y/n) "; then
        return 0
    else
        info "Sync cancelled by user."
        exit 0
    fi
}

# Show diff for a specific file
#
# Args:
#   $1 - File path (relative)
#   $2 - Type: "remote" or "local"
#
# Returns:
#   0 - Success
show_file_diff() {
    local file="$1"
    local change_type="$2"
    local encrypted_file="${file}.age"

    echo ""
    title "Diff for: $file"
    echo ""

    if [[ "$change_type" == "remote" ]]; then
        local temp_file="$TEMP_DIR/remote_decrypted_temp_$$.txt"

        local identity_file
        ensure_age_identity
        identity_file="$_AGE_IDENTITY_FILE"

        git show HEAD:"$encrypted_file" 2>/dev/null | age -d -i "$identity_file" -o "$TEMP_DIR/current_decrypted" 2>/dev/null || true
        git show @{upstream}:"$encrypted_file" 2>/dev/null | age -d -i "$identity_file" -o "$TEMP_DIR/remote_decrypted" 2>/dev/null || true

        if [[ -f "$TEMP_DIR/current_decrypted" ]] && [[ -f "$TEMP_DIR/remote_decrypted" ]]; then
            if command_exists diff; then
                diff -u "$TEMP_DIR/current_decrypted" "$TEMP_DIR/remote_decrypted" || true
            else
                echo "Current version:"
                cat "$TEMP_DIR/current_decrypted"
                echo ""
                echo "Remote version:"
                cat "$TEMP_DIR/remote_decrypted"
            fi
        fi

        rm -f "$TEMP_DIR/current_decrypted" "$TEMP_DIR/remote_decrypted"
    else
        local temp_hash_file="$TEMP_DIR/temp_hashes_local"
        hashit "$DECRYPTED_DIR" "$temp_hash_file"
        
        echo "Changes detected in local file."
        if [[ -f "$DECRYPTED_DIR/$file" ]]; then
            echo "Current content:"
            cat "$DECRYPTED_DIR/$file"
        fi
    fi

    echo ""
    if [[ -t 0 ]]; then
        read -p "Press Enter to continue..."
    else
        echo "Press Enter to continue..."
        read < /dev/tty
    fi
}

# Main entry point for encrypted files synchronization
#
# Handles:
#   - Bitwarden authentication
#   - Age encryption/decryption
#   - Git operations on encrypted repository
#   - Merge conflict resolution
#
# Returns:
#   0 - Success
#   Non-zero on failure
#
# Side Effects:
#   - May create/update DECRYPTED_DIR
#   - May commit/push changes to remote
#   - Registers cleanup trap on EXIT
main() {
  title "Synchronizing Private files"

  if ! ensure_github_auth; then
    error "GitHub authentication required to sync encrypted files"
    exit 1
  fi

  if ! check_github_repo_exists "$REMOTE_REPO"; then
    error "Private repository does not exist: $REMOTE_REPO"
    echo ""
    echo "Please run setup.sh to create the private repository:"
    echo "  ~/env/scripts/install/setup.sh"
    echo ""
    echo "Or manually create a private repo and update PRIVATE_URL in ~/env/config/repo.conf"
    exit 1
  fi

  if ! command_exists bw; then
    error "Command BW not found, quitting"
    exit 1
  fi
    
  # Ensure age is installed
  log_debug "Ensuring AGE is installed and setting up the secret from BW"
  ensure_age_installed
  
  if ! get_secret_keys; then
    if [[ -z "${BW_AUTH_STATUS:-}" ]]; then
      warning "Bitwarden authentication skipped or failed"
      echo ""
      echo "Encrypted files sync requires Bitwarden. You can:"
      echo "  1. Set BW_EMAIL, BW_CLIENTID, BW_CLIENTSECRET in your environment"
      echo "  2. Run: bw login"
      echo "  3. Re-run this script after authenticating"
    else
      log_debug "Bitwarden unavailable, skipping encrypted sync"
    fi
    exit 0
  fi

  # Cache the age identity locally (0600) so unattended syncs (cron)
  # never need the Bitwarden master password. Remove the file to force
  # vault retrieval again (e.g. after key rotation).
  local age_cache="$HOME/.config/age/secret"
  if [[ ! -f "$age_cache" ]]; then
    mkdir -p "$(dirname "$age_cache")"
    printf '%s\n' "$AGE_SECRET" > "$age_cache"
    chmod 600 "$age_cache"
    info "Cached age identity to $age_cache"
  fi

  # One private identity file for every decryption in this run; the EXIT
  # trap removes it
  ensure_age_identity

  # Create necessary directories
  mkdir -p "$TEMP_DIR"
  
  # if github_access_denied; then
  #   GITHUB_SSH_PRIVATE_KEY=${GITHUB_SSH_PRIVATE_KEY:-bw get password GITHUB_SSH_PRIVATE_KEY}
  #   TEMP_SSH_IDENTITY_FILE=$(mktemp); chmod 600 $TEMP_SSH_IDENTITY_FILE; 
  #   echo -e $GITHUB_SSH_PRIVATE_KEY > $TEMP_SSH_IDENTITY_FILE
  #   TEMP_SSH_FILE=$(mktemp); chmod +x $TEMP_SSH_FILE; 
  #   echo "ssh -i $TEMP_SSH_IDENTITY_FILE " '$@' > $TEMP_SSH_FILE
  #   echo executable: $TEMP_SSH_FILE
  #   GIT_SSH="$TEMP_SSH_FILE" 
  # fi

  if [[ ! -d "$DECRYPTED_DIR" ]]; then
    # Initial decrypt after clone

    if [[ ! -d "$LOCAL_REPO_PATH/.git" ]]; then
        if ! clone_private_repo "$LOCAL_REPO_PATH" "$REMOTE_REPO"; then
            error "Failed to clone private repository"
            exit 1
        fi
    fi
    
    info "Initial Decrypting now from $LOCAL_REPO_PATH to $DECRYPTED_DIR"
    decrypt_recursive "$LOCAL_REPO_PATH" "$DECRYPTED_DIR"
    hashit "$DECRYPTED_DIR" "$LOCAL_HASH_FILE"
    chmod -R go-rwx "$DECRYPTED_DIR"
    if [[ ! -d "$DECRYPTED_DIR/ssh" ]] || [[ -z "$(ls -A "$DECRYPTED_DIR/ssh" 2>/dev/null)" ]]; then
      warning "Decrypted ssh directory is empty or missing: $DECRYPTED_DIR/ssh"
      warning "Ensure sync_dotfiles.sh has run to create ~/.ssh symlink"
    fi
  fi
  
  
  if [[ ! -d "$LOCAL_REPO_PATH/.git" ]]; then
    info "Re-initializing git in encrypted dir..."
    rm -rf "$LOCAL_REPO_PATH"
    if ! clone_private_repo "$LOCAL_REPO_PATH" "$REMOTE_REPO"; then
        error "Failed to re-clone private repository"
        exit 1
    fi
    hashit "$DECRYPTED_DIR" "$LOCAL_HASH_FILE"
    exit 0
  fi
#   local_changed=$(git status --porcelain | wc -l)
#   local_changed=$([[ -n "$(git status --porcelain)" ]] && info 1 || info 0)

  # Check for remote changes
  cd "$LOCAL_REPO_PATH" || exit 1
  log_debug "Checking for remote changes..."
  git fetch 2>/dev/null || true
  log_debug "Checking if there are any updates in local"
  
  # Handle empty repos (no commits yet)
  if ! git rev-parse HEAD &>/dev/null; then
    log_debug "Empty repository (no commits)"
    if [[ -d "$DECRYPTED_DIR" ]] && [[ -n "$(ls -A "$DECRYPTED_DIR" 2>/dev/null)" ]]; then
      info "Local files exist but repo is empty - will push local changes"
      local_changed=1
      remote_changed=0
    else
      info "Empty repo and no local files - nothing to sync"
      exit 0
    fi
  else
    local_current=$(git rev-parse HEAD)
    log_debug "Checking if there are any updates in remote"
    remote_current=$(git rev-parse @{upstream} 2>/dev/null || echo "$local_current")
    
    remote_changed=0
      
    if [[ "$local_current" != "$remote_current" ]]; then
      info "Remote has changes."
      remote_changed=1
    else
      log_debug "Remote is up-to-date."
    fi
    
    # Check if local decrypted files changed
    log_debug "Checking for local changes..."
    local_changed=0

    if has_changed "$DECRYPTED_DIR" "$LOCAL_HASH_FILE"; then
      log_debug "Local files unchanged."
    else
      info "Local files have changed."
      local_changed=1
    fi
  fi

  # # If CHECK_ONLY does not exist, set it to 0
  # CHECK_ONLY=${CHECK_ONLY:-1}
  # if [[ $CHECK_ONLY -eq 1 ]]; then
  #   exit 0
  # fi

  # Case 1: No changes anywhere
  if [[ $remote_changed -eq 0 ]] && [ "$local_changed" -eq 0 ]; then
    log_debug "No changes detected. Nothing to do."
    exit 0
  fi
  
  # Reset LOCAL_REPO_PATH to github head
  cd "$LOCAL_REPO_PATH" || exit 1
  git reset --hard HEAD && git clean -fd


  # Case 2: Only remote changed
  if [[ $remote_changed -eq 1 ]] && [ "$local_changed" -eq 0 ]; then
    show_changed_files_and_confirm "remote"

    info "Pulling remote changes..."
    git pull || { error "Failed to pull remote changes."; exit 1; }
    rm -rf "$DECRYPTED_DIR"/*
    decrypt_recursive "$LOCAL_REPO_PATH" "$DECRYPTED_DIR"
    chmod -R go-rwx "$DECRYPTED_DIR"
    hashit "$DECRYPTED_DIR" "$LOCAL_HASH_FILE"
    log_debug "Local files updated successfully."
    exit 0
  fi
  
  # Case 3: Only local changed
  if [[ $remote_changed -eq 0 ]] && [ "$local_changed" -eq 1 ]; then
    show_changed_files_and_confirm "local"

    info "Encrypting and pushing local changes..."

    # The decrypted tree must never be group/world readable, on this path too
    chmod -R go-rwx "$DECRYPTED_DIR"

    #TODO: sync only files that were changed / added / removed

    # Remove old encrypted files
    find "$LOCAL_REPO_PATH" -name "*.age" -type f -delete

    # Encrypt all decrypted files
    encrypt_recursive "$DECRYPTED_DIR" "$LOCAL_REPO_PATH"

    # Commit and push
    cd "$LOCAL_REPO_PATH" || exit 1
    git add .
    git commit -m "Update encrypted files: $(date)" \
      || warning "Nothing to commit for encrypted update."
    git push || { error "Failed to push changes."; exit 1; }
    mv "$TEMP_DIR/temp_hashes" "$LOCAL_HASH_FILE"
    log_debug "Local changes encrypted and pushed successfully."
    exit 0
  fi
  
  # Case 4: Both changed
  if [[ $remote_changed -eq 1 ]] && [ "$local_changed" -eq 1 ]; then
    title "Both Remote and Local Changes Detected"
    echo ""

    # Show local changes
    local changed_files=()
    local file_index=1
    info "Local changes:"
    echo ""
    local temp_hash_file="$TEMP_DIR/temp_hashes_local"
    hashit "$DECRYPTED_DIR" "$temp_hash_file"
    while IFS= read -r local_file; do
        [[ -z "$local_file" ]] && continue
        changed_files+=("$local_file")
        echo "  [$file_index] $local_file"
        ((file_index++))
    done < <(diff "$LOCAL_HASH_FILE" "$temp_hash_file" 2>/dev/null | grep "^>" | awk '{for (i=3; i<=NF; i++) printf $i " "; print ""}' | sed 's/ $//')

    # Show remote changes
    echo ""
    info "Remote changes:"
    echo ""
    cd "$LOCAL_REPO_PATH" || exit 1
    local remote_index=1
    while IFS= read -r file; do
        [[ -z "$file" ]] && continue
        base_name="${file%.age}"
        changed_files+=("$base_name (remote)")
        echo "  [$remote_index] $base_name"
        ((remote_index++))
    done < <(git diff --name-only HEAD @{upstream} 2>/dev/null)

    if [[ ${#changed_files[@]} -eq 0 ]]; then
        echo "  No specific file changes detected."
    fi

    echo ""
    if prompt_yn "Do you want to merge and push the changes? (y/n) "; then
        :
    else
        info "Sync cancelled by user."
        exit 0
    fi

    rm "$TEMP_DIR/temp_hashes"

    # Create temporary directory for remote files
    REMOTE_TEMP="$TEMP_DIR/remote_decrypted"
    mkdir -p "$REMOTE_TEMP"

    # The working tree was reset to HEAD above, so there is nothing to
    # stash — pull the remote version directly. (A previous stash/pop
    # pair here always failed: no stash entry exists on a clean tree.)
    git pull || { error "Failed to pull remote changes during merge."; exit 1; }

    # Decrypt remote files
    decrypt_recursive "$LOCAL_REPO_PATH" "$REMOTE_TEMP"

    # Merged directory
    MERGED_DIR="$TEMP_DIR/merged"
    rm -rf "$MERGED_DIR"
    mkdir -p "$MERGED_DIR"

    # Merge changes
    merge_changes "$REMOTE_TEMP" "$DECRYPTED_DIR" "$MERGED_DIR"

    # Remove old decrypted and encrypted files
    rm -rf "$DECRYPTED_DIR"/*
    find "$LOCAL_REPO_PATH" -name "*.age" -type f -delete

    # Copy merged files to decrypted directory
    cp -R "$MERGED_DIR/"* "$DECRYPTED_DIR/" 2>/dev/null || true
    chmod -R go-rwx "$DECRYPTED_DIR"

    # Encrypt merged files
    encrypt_recursive "$DECRYPTED_DIR" "$LOCAL_REPO_PATH"

    # Update hash file
    hashit "$DECRYPTED_DIR" "$LOCAL_HASH_FILE"

    # Commit and push
    cd "$LOCAL_REPO_PATH" || exit 1
    git add .
    git commit -m "Merge changes: $(date)" \
      || warning "Nothing to commit after merge."
    git push || { error "Failed to push merged changes."; exit 1; }

    log_debug "Files merged, encrypted, and pushed successfully."
    exit 0
  fi
}

# Cleanup temporary files on exit
#
# Called automatically by trap on EXIT
#
# Returns:
#   0 - Success
#
# Side Effects:
#   - Removes TEMP_DIR
cleanup() {
  log_debug "Cleaning up temporary files..."
  _cleanup_age_identity
  rm -rf "$TEMP_DIR"
  log_debug "Done cleanup."
}

# Set cleanup on exit (single trap — chains age-identity cleanup + tempdir cleanup)
trap cleanup EXIT

# Run only when executed. Sourced, the file just loads its functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main
fi

