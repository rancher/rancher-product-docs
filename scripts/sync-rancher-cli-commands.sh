#!/usr/bin/env bash
set -euo pipefail

UPSTREAM_REPO="rancher/rancher-cli"
GITHUB_API="https://api.github.com/repos/${UPSTREAM_REPO}/releases"
TARGET_TAG="${TARGET_TAG:-}"
INCLUDE_PRERELEASES="${INCLUDE_PRERELEASES:-true}"

github_get() {
  local url="$1"
  local accept="${2:-application/vnd.github+json}"
  local auth_header=()
  if [[ -n "${GH_TOKEN:-}" ]]; then
    auth_header=(-H "Authorization: Bearer ${GH_TOKEN}")
  fi
  curl -fsSL \
    -H "Accept: ${accept}" \
    -H "User-Agent: rancher-product-docs-cli-sync" \
    "${auth_header[@]}" \
    "$url"
}

# 1. Resolve target or latest release from rancher/rancher-cli
if [[ -n "$TARGET_TAG" ]]; then
  RELEASE_JSON="$(github_get "${GITHUB_API}/tags/${TARGET_TAG}")"
else
  RELEASES_JSON="$(github_get "${GITHUB_API}?per_page=20")"
  if [[ "$INCLUDE_PRERELEASES" == "true" ]]; then
    RELEASE_JSON="$(printf '%s' "$RELEASES_JSON" | jq -c '[.[] | select(.draft == false)][0]')"
  else
    RELEASE_JSON="$(printf '%s' "$RELEASES_JSON" | jq -c '[.[] | select(.draft == false and .prerelease == false)][0]')"
  fi
fi

NEW_TAG="$(printf '%s' "$RELEASE_JSON" | jq -r '.tag_name // empty')"
RELEASE_URL="$(printf '%s' "$RELEASE_JSON" | jq -r '.html_url // empty')"

if [[ -z "$NEW_TAG" ]]; then
  echo "Error: Could not resolve a matching release in ${UPSTREAM_REPO}." >&2
  exit 1
fi

# 2. Fetch COMMANDS.md for the resolved release tag
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

COMMANDS_MD="${TMP_DIR}/COMMANDS.md"
github_get "https://raw.githubusercontent.com/${UPSTREAM_REPO}/${NEW_TAG}/COMMANDS.md" "text/plain" > "$COMMANDS_MD"

ANY_UPDATED="false"
OLD_TAG_REPORTED=""
TODAY="$(date -u +%Y-%m-%d)"

while IFS= read -r DOC_PATH; do
  DOC_PATH="$(printf '%s' "$DOC_PATH" | xargs)"
  [[ -z "$DOC_PATH" ]] && continue

  if [[ ! -f "$DOC_PATH" ]]; then
    echo "Skipping missing file: ${DOC_PATH}" >&2
    continue
  fi

  OLD_TAG="$(perl -ne 'if (m{https://github\.com/rancher/rancher-cli/blob/([^/]+)/COMMANDS\.md}) { print $1; exit }' "$DOC_PATH")"
  if [[ -n "$OLD_TAG" && -z "$OLD_TAG_REPORTED" ]]; then
    OLD_TAG_REPORTED="$OLD_TAG"
  fi

  if [[ "$OLD_TAG" == "$NEW_TAG" ]]; then
    echo "No update needed for ${DOC_PATH} (already at ${NEW_TAG})"
    continue
  fi

  # 3. Extract existing AsciiDoc admonition blocks per subsection from current Commands section
  NOTES_DIR="${TMP_DIR}/notes"
  mkdir -p "$NOTES_DIR"
  awk -v notes_dir="$NOTES_DIR" '
    /^\[#_commands\]$/ { in_cmd=1; next }
    /^\[#_limitations\]$/ { in_cmd=0 }
    !in_cmd { next }
    /^=== / {
      heading = substr($0, 5)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", heading)
      next
    }
    ($0 == "[NOTE]" || $0 == "[TIP]" || $0 == "[IMPORTANT]" || $0 == "[CAUTION]" || $0 == "[WARNING]") && heading != "" {
      in_admon = 1
      admon_buf = $0 "\n"
      delim_count = 0
      next
    }
    in_admon {
      admon_buf = admon_buf $0 "\n"
      if ($0 == "====") {
        delim_count++
        if (delim_count == 2) {
          in_admon = 0
          file = notes_dir "/" heading ".admonitions"
          printf "%s\n", admon_buf >> file
          close(file)
        }
      }
    }
  ' "$DOC_PATH"

  # 4. Convert COMMANDS.md command tables and admonitions into AsciiDoc (ignoring prose-only sections)
  NEW_COMMANDS_ADOC="${TMP_DIR}/new_commands.adoc"
  NEW_TAG="$NEW_TAG" NOTES_DIR="$NOTES_DIR" perl -0777 -ne '
    use strict;
    use warnings;

    my $tag = $ENV{NEW_TAG};
    my $notes_dir = $ENV{NOTES_DIR};

    sub slugify {
      my ($h) = @_;
      $h =~ s/^\s+|\s+$//g;
      $h = lc($h);
      $h =~ s/[^a-z0-9]+/_/g;
      $h =~ s/^_+|_+$//g;
      return "[#_$h]";
    }

    sub convert_md_link {
      my ($label, $target, $tag) = @_;
      # Absolute URLs -> url[label]
      if ($target =~ m{^(?:https?|mailto):}) {
        return "${target}[${label}]";
      }
      # Same-page anchor links -> <<_anchor,label>>
      if ($target =~ m{^#(.+)$}) {
        my $anchor = lc($1);
        $anchor =~ s/[^a-z0-9]+/_/g;
        $anchor =~ s/^_+|_+$//g;
        return "<<_${anchor},${label}>>";
      }
      # Relative repo file links (e.g., REFERENCE.md#cluster-provisioning) -> GitHub release blob URL
      $target =~ s{^\./+}{};
      $target =~ s{^/+}{};
      return "https://github.com/rancher/rancher-cli/blob/${tag}/${target}[${label}]";
    }

    sub md_to_adoc {
      my ($txt, $in_table) = @_;
      $txt =~ s/^\s+|\s+$//g;
      # Convert Markdown links (both absolute and relative) -> AsciiDoc syntax
      $txt =~ s{\[([^\]]+)\]\(([^)]+)\)}{convert_md_link($1, $2, $tag)}ge;
      # **bold** -> *bold*
      $txt =~ s{\*\*([^*]+)\*\*}{\*$1\*}g;
      # Escape unescaped pipes inside table cells
      if ($in_table) {
        $txt =~ s{(?<!\\)\|}{\\|}g;
      }
      return $txt;
    }

    sub capitalize_products {
      my ($txt) = @_;
      my %products = (
        elemental     => "Elemental",
        fleet         => "Fleet",
        harvester     => "Harvester",
        rancher       => "Rancher",
        rke2          => "RKE2",
        k3s           => "K3s",
        longhorn      => "Longhorn",
        kubewarden    => "Kubewarden",
        neuvector     => "NeuVector",
        turtles       => "Turtles",
        observability => "Observability",
      );
      my $pattern = join("|", keys %products);

      # Split on inline code (`...`) and AsciiDoc URL macros (https://...[...]) so only prose is modified
      my @parts = split /(`[^`]+`|https?:\/\/[^\s\[]+\[[^\]]*\])/, $txt;
      for my $part (@parts) {
        next if !defined $part || $part =~ /^`/ || $part =~ /^https?:\/\//;
        $part =~ s/\b($pattern)\b/$products{lc($1)}/gi;
      }
      return join("", @parts);
    }

    sub is_prime_entry {
      my ($cmd, $desc) = @_;
      my $clean = lc($cmd);
      $clean =~ s/^[`\s]+|[`\s]+$//g;
      my @prefixes = (
        "create oidc-client",
        "oidc-client ",
        "cluster set-autoscaling",
        "cluster clear-autoscaling",
        "cluster pause-autoscaling",
        "cluster resume-autoscaling",
      );
      for my $p (@prefixes) {
        return 1 if index($clean, $p) == 0;
      }
      return (lc($desc) =~ /rancher prime feature/) ? 1 : 0;
    }

    my @out = (
      "[#_commands]",
      "== Commands",
      "",
      "The following commands are available in {rancher-product-name} CLI as of https://github.com/rancher/rancher-cli/blob/$tag/COMMANDS.md[`release $tag`]. For the live catalog, which also lists the generated `get <kind>`, `patch <kind>` and `delete <kind>` commands, run `rancher schema`; `rancher schema <command>` shows one command in detail. Refer to the https://github.com/rancher/rancher-cli/blob/$tag/REFERENCE.md[CLI reference] for further architectural details.",
      "",
    );

    my @lines = split /\r?\n/, $_;
    my $i = 0;

    while ($i < scalar(@lines)) {
      my $line = $lines[$i];
      $line =~ s/^\s+|\s+$//g;

      if ($line =~ /^# / && $line !~ /^## /) {
        $i++;
        next;
      }

      if ($line =~ /^#{2,3}\s+(.+)$/) {
        my $heading = $1;
        $heading =~ s/^\s+|\s+$//g;
        my $anchor = slugify($heading);
        my $is_prime_section = (lc($heading) eq "oidc client") ? 1 : 0;

        my @header_out = ();
        my @body_out = ();
        my $has_table = 0;
        my $has_md_admonition = 0;

        push @header_out, q{ifeval::["{build-type}" != "community"]} if $is_prime_section;
        push @header_out, $anchor;
        push @header_out, "=== $heading";
        push @header_out, "";

        $i++;
        while ($i < scalar(@lines) && $lines[$i] !~ /^\s*#{1,3}\s+/) {
          my $row = $lines[$i];
          $row =~ s/^\s+|\s+$//g;

          # Parse Markdown admonitions (> [!NOTE|TIP|IMPORTANT|CAUTION|WARNING] or > **Note:** etc.)
          my ($admon_type, $first_text);
          if ($row =~ /^>\s*\[!(NOTE|TIP|IMPORTANT|CAUTION|WARNING)\]\s*(.*)$/i) {
            $admon_type = uc($1);
            $first_text = $2;
          } elsif ($row =~ /^>\s*\*{1,2}(Note|Tip|Important|Caution|Warning)\*{1,2}:?\s*(.*)$/i) {
            $admon_type = uc($1);
            $first_text = $2;
          }

          if (defined $admon_type) {
            my @admon_lines = ();
            if (defined $first_text && $first_text ne "") {
              push @admon_lines, capitalize_products(md_to_adoc($first_text, 0));
            }
            $i++;
            while ($i < scalar(@lines) && $lines[$i] =~ /^\s*>/) {
              my $bline = $lines[$i];
              $bline =~ s/^\s*>\s?//;
              $bline =~ s/\s+$//;
              if ($bline eq "") {
                push @admon_lines, "";
              } else {
                push @admon_lines, capitalize_products(md_to_adoc($bline, 0));
              }
              $i++;
            }
            shift @admon_lines while @admon_lines && $admon_lines[0] eq "";
            pop @admon_lines while @admon_lines && $admon_lines[-1] eq "";

            if (@admon_lines) {
              $has_md_admonition = 1;
              push @body_out, "[$admon_type]";
              push @body_out, "====";
              push @body_out, @admon_lines;
              push @body_out, "====";
              push @body_out, "";
            }
            next;
          }

          # Parse Markdown tables; ignore non-table prose and HTML comments
          if ($row =~ /^\|/ && ($i + 1) < scalar(@lines) && $lines[$i + 1] =~ /^\s*\|[\s:-]+\|/) {
            $has_table = 1;
            push @body_out, q{[cols="1,2",options="header"]};
            push @body_out, "|===";
            my $hdr = $row;
            $hdr =~ s/^\||\|$//g;
            my @hcols = map { s/^\s+|\s+$//gr } split /\|/, $hdr, 2;
            push @body_out, "| $hcols[0] | $hcols[1]";
            push @body_out, "";
            $i += 2;

            while ($i < scalar(@lines) && $lines[$i] =~ /^\s*\|/) {
              my $r = $lines[$i];
              $r =~ s/^\s*\||\|\s*$//g;
              my ($cmd_raw, $desc_raw) = split /(?<!\\)\|/, $r, 2;
              if (defined $cmd_raw && defined $desc_raw) {
                my $cmd_adoc = md_to_adoc($cmd_raw, 1);
                my $desc_adoc = capitalize_products(md_to_adoc($desc_raw, 1));
                if ($desc_adoc ne "" && $desc_adoc !~ /[.!?]$/) {
                  $desc_adoc .= ".";
                }
                my $wrap = (!$is_prime_section && is_prime_entry($cmd_raw, $desc_raw)) ? 1 : 0;

                push @body_out, q{ifeval::["{build-type}" != "community"]} if $wrap;
                push @body_out, "| $cmd_adoc";
                push @body_out, "| $desc_adoc";
                push @body_out, "endif::[]" if $wrap;
                push @body_out, "";
              }
              $i++;
            }

            push @body_out, "|===";
            push @body_out, "";
            next;
          }

          $i++;
        }

        if ($has_table) {
          push @out, @header_out;
          if (!$has_md_admonition) {
            my $admon_file = "$notes_dir/$heading.admonitions";
            if (-f $admon_file) {
              open my $nf, "<:utf8", $admon_file;
              local $/;
              my $admon_content = <$nf>;
              close $nf;
              $admon_content =~ s/\s+$//;
              push @out, $admon_content;
              push @out, "";
            }
          }
          push @out, @body_out;
          if ($is_prime_section) {
            push @out, "endif::[]";
            push @out, "";
          }
        }
        next;
      }

      $i++;
    }

    my $result = join("\n", @out);
    $result =~ s/\s+$/\n\n/;
    print $result;
  ' "$COMMANDS_MD" > "$NEW_COMMANDS_ADOC"

  # 5. Splice updated Commands section and :revdate: into target .adoc file
  UPDATED_ADOC="${TMP_DIR}/updated.adoc"
  NEW_COMMANDS_ADOC="$NEW_COMMANDS_ADOC" TODAY="$TODAY" perl -0777 -pe '
    BEGIN {
      open my $fh, "<:utf8", $ENV{NEW_COMMANDS_ADOC} or die $!;
      local $/;
      $main::replacement = <$fh>;
      close $fh;
    }
    my $today = $ENV{TODAY};
    s/^:revdate:\s*\d{4}-\d{2}-\d{2}/:revdate: $today/m;
    s/\Q[#_commands]\E\n== Commands.*?(?=\Q[#_limitations]\E\n== Limitations)/$main::replacement/s
      or die "Could not locate Commands section boundaries\n";
  ' "$DOC_PATH" > "$UPDATED_ADOC"

  if ! cmp -s "$DOC_PATH" "$UPDATED_ADOC"; then
    mv "$UPDATED_ADOC" "$DOC_PATH"
    ANY_UPDATED="true"
    echo "Updated ${DOC_PATH}: ${OLD_TAG} -> ${NEW_TAG}"
  else
    echo "No update needed for ${DOC_PATH} (already at ${NEW_TAG})"
  fi
done <<< "${DOC_FILES:-}"

# 6. Export GitHub Actions step outputs
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "updated=${ANY_UPDATED}"
    echo "new_tag=${NEW_TAG}"
    echo "old_tag=${OLD_TAG_REPORTED}"
    echo "release_url=${RELEASE_URL}"
  } >> "$GITHUB_OUTPUT"
fi