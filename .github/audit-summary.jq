# Formats `cargo audit --json` into a readable GitHub job-summary.
# Vulnerabilities first as a table, then warnings grouped by kind.
(reduce (.warnings|to_entries[]) as $e (0; . + ($e.value|length))) as $wcount
| "## Dependency audit\n\n"
+ "**\(.vulnerabilities.count) vulnerabilities**"
+ (if $wcount>0 then " · \($wcount) warnings" else "" end)
+ "\n\n"
+ (if .vulnerabilities.count>0 then
    "### Vulnerabilities\n\n| Crate | Version | Fixed in | Advisory | Issue |\n|---|---|---|---|---|\n"
    + ([ .vulnerabilities.list[]
         | "| \(.package.name) | \(.package.version) | "
           + (if (.versions.patched|length)>0 then (.versions.patched|join(", ")) else "**none**" end)
           + " | [\(.advisory.id)](https://rustsec.org/advisories/\(.advisory.id)) | \(.advisory.title) |"
       ] | join("\n")) + "\n"
   else "No vulnerabilities.\n" end)
+ (if $wcount>0 then
    "\n### Warnings\n\n"
    + ([ .warnings|to_entries[]
         | "- **\(.key)** (\(.value|length)): " + (.value|map(.package.name)|unique|join(", "))
       ] | join("\n")) + "\n"
   else "" end)
