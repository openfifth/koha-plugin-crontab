# Crontab

This is a plugin for [Koha](http://koha-community.org) that simplifies the management of a koha instances local crontab.

We put the power in the hands of the user by exposing the local crontab to them as an administration tool plugin, allowing them to edit
existing lines, schedules and environment as well as adding new jobs all from within the staff UI. Existing, unmanaged system crontab
entries are shown for reference and can be migrated into plugin management with a single click.

# Configuration

## Configuration Page

The plugin provides a configuration page accessible via the "Configure" action in the Koha plugins interface. This page allows administrators to:

- **User Allowlist**: Restrict access to the plugin by specifying a comma-separated list of borrowernumbers using the build in user search picker
- **Script Policy**: Define which subset of KOHA_CRON commands/scripts are permitted to run, and optionally mark individual scripts as non-repeatable (only one scheduled instance at a time), restricted to specific hours of the day, or as requiring specific command-line options to have a value before a job can be saved (recommended for security)
- **Logging**: Toggle whether job add/edit/delete/enable/disable actions are recorded to Koha's action log
- **Backup Retention**: How many crontab backups to keep before older ones are pruned (default: 10)

Backups are kept outside the plugin so they survive uninstalling it (Koha deletes the plugin's own directory then): in `koha-crontab-plugin/` under the `backupdir` set in `koha-conf.xml` (`/var/spool/koha/<instance>` on package installs) when the Koha user can write there, otherwise in `.crontab_backups/` in the instance's directory (`/var/lib/koha/<instance>` on package installs). Only if neither is writable are they kept under the plugin's own directory, which is deleted on uninstall. Backups from older versions in the plugin directory are still listed.

Uninstalling the plugin leaves its jobs in the crontab as ordinary cron entries, and takes a final backup first when a backup directory is available.

### Versions and restoring

The **Versions** tab lists the crontab backups (one per state, newest first), shows what changed against the current crontab, and can restore one. The current crontab is backed up before a restore, so it can be undone. A restore is checked like adding or enabling the jobs in it: a version containing a plugin-managed job that could not be saved today (script no longer permitted by the policy, unsupported command syntax, missing required option, repeated non-repeatable script, job-level environment variable) is refused and the reasons are shown.

The script policy can also be set from a server file in koha-conf.xml (see below).

**An empty script policy means no scripts can be scheduled.** Nothing is permitted until the policy lists scripts (on the Configure page, or in a server policy file; see below). On a fresh install the plugin seeds a short list of the routine scheduled jobs librarians most often want to control (`runreport.pl`, `longoverdue.pl`, `update_patrons_category.pl`, `process_message_queue.pl`, `holds/holds_reminder.pl`) from [`default-policy.yaml`](Koha/Plugin/Com/OpenFifth/Crontab/default-policy.yaml) inside the plugin. Scripts that can do a lot of damage with the wrong arguments (`cleanup_database.pl`, `gather_print_notices.pl`) are deliberately left out; add them yourself if you want them. The seed happens once, at install time: it can be freely edited from the Configure page afterwards, and upgrading never overwrites a policy you've already configured. If a server policy file is configured, nothing is seeded, because the server policy applies as written.

## Chained steps and today's date

### Chained steps

A job can run several commands in order, each **only if the previous one succeeded** (shell `&&`). That keeps the order even when an earlier step overruns its time slot, which two separate jobs scheduled an hour apart cannot promise. In the job form, build a command with the script browser and parameter builder, click **Add as a step**, and repeat; the steps can be reordered, edited and removed. Whatever is left in the command box when you save becomes the last step, so a one-command job works as it always has.

Example: Friday-evening patron expiry, delete first and then move the category, each using the day it runs:

1. `$KOHA_CRON_PATH/delete_patrons.pl --category_code GS --expired_before=$(date +%F) --confirm`
2. `$KOHA_CRON_PATH/update_patrons_category.pl --from=GS --to=EXPST --where "dateexpiry < '$(date +%F)'" --confirm`

The chain is stored as an ordered list of steps (`# @step-1:`, `# @step-2:` comments in the job's block) and the plugin writes the `&&` itself. Every step is checked on its own, exactly as a single command is: it must be an approved script, satisfy the script's required options and bare arguments, and respect `non_repeatable` and `allowed_hours`. A `non_repeatable` script can appear once per chain. A step that fails the check names itself ("Step 2: ...").

Over the REST API a job has either `command` (one command, unchanged) or `steps` (a list of up to 10 commands); sending both is refused. Responses always include `steps`; for a chain `command` is the rendered line, shown for display only (sending it back as `command` is refused because it contains `&&`).

**Migrating a chained system entry.** A system crontab entry that chains commands with `&&` can be migrated into a job when **every** command in it is a script the policy permits; the commands become the steps. The line is split only at a `&&` with whitespace on both sides, and each piece must then pass the same strict single-command check as any command, so a `&&` inside quotes, `;`, `|`, `||`, a lone `&`, other substitution, or a single command the policy does not permit leaves the whole entry unmigratable (the error names the step). The plugin rewrites the line from its steps, so spacing around `&&` is normalised; the job is named after its scripts (`a.pl + b.pl`).

### Today's date: `$(date +FORMAT)` and `$(date -d '-7 days' +FORMAT)`

A command's arguments may contain `$(date +FORMAT)`, replaced with the date or time each time the job runs, or `$(date -d '-7 days' +FORMAT)` for a date relative to it (for example `--expired_before=$(date -d '-7 days' +%F)` for "a week ago"). These two are the only command substitutions allowed, and they are fixed patterns, not general substitution:

- The command inside must be exactly `date +FORMAT` or `date -d 'OFFSET' +FORMAT`: no other command, nothing nested, and no other options (no `-u`, `-f`, `-I`, `--date`, a second `-d`).
- `OFFSET` is a sign (`+` or `-`), one to four digits, one space and one of `day`, `days`, `week`, `weeks`, `month`, `months`, `year`, `years`, in single quotes: `-d '-7 days'`, `-d '+1 month'`. It is not the free-text language GNU date's `-d` normally accepts, so `'7 days ago'`, `yesterday`, `@epoch`, time zones, hours/minutes/seconds, several offsets and unsigned numbers are all refused. Month and year arithmetic follows GNU date, so `-1 month` from 31 March gives 3 March.
- `FORMAT` starts with a conversion and contains only numeric conversions (`%Y %y %m %d %H %I %M %S %j %u %w %U %W %V %G %g %C %s`, and the shorthands `%F %T %D %R`) and the separators `- _ . : /` and digits. Conversions that vary by locale or pad with spaces (`%e %k %c %x %a %b`), `%n`, `%t`, `%%`, flags (`%-d`) and any quoting are refused. The result is therefore always a single word with no spaces, glob characters or leading `-`.
- It works bare or inside double quotes. It does **not** work inside single quotes (the shell would not expand it), so that is refused rather than silently doing nothing. It cannot be the script itself or part of an option's name (`--$(date +%s)=1`).

In a crontab line a bare `%` means newline, so the plugin writes every `%` as `\%` and reads it back as `%`. You always type and see a plain `%`. A literal `%` elsewhere (`--like 50%`) works for the same reason.

### What this does and does not allow

Allowed: several approved scripts joined with `&&` by the plugin; `$(date +FORMAT)` as above; quoting, `$NAME`/`${NAME}` and redirections as before.

Still refused, in any step: `;`, `|`, `||`, a bare `&`, a typed `&&`, backticks, any other `$(...)`, subshells, here-documents, newlines, job-level environment variables, a word starting with `#` (a shell comment would silently drop the rest of the line), and a script that is not on the policy. A job's line is trusted only while it is exactly what its recorded steps render to; a hand-edited chain is flagged, cannot be enabled, and is not restored from a backup.

Not changed: allowing a script allows whatever it can do with any arguments (see below), and a step's redirections (`> file`) can overwrite any file the Koha user can write.

## Policy files

The script policy is a YAML document. The same schema is used by the server policy file (see `koha_plugin_crontab_script_policy` below) and is what the Configure page stores for the library policy. The shipped [`default-policy.yaml`](Koha/Plugin/Com/OpenFifth/Crontab/default-policy.yaml) is a complete, commented example.

```yaml
# Which scripts under $KOHA_CRON_PATH may be scheduled. A script not listed here
# cannot be added to the crontab through the plugin.
scripts:
  - path: runreport.pl
  - path: cleanup_database.pl
    non_repeatable: true          # only one scheduled instance at a time
    allowed_hours: "0-5,22-23"    # only run overnight
  - path: longoverdue.pl
    required_options: [lost, charge]   # must be present in the command
  - path: holds/holds_reminder.pl
```

`path` is relative to `KOHA_CRON_PATH` and names either a script or a directory:

- a script: `runreport.pl`, `holds/holds_reminder.pl`, or just the file name (`nightly.pl` covers `batch/nightly.pl`);
- a directory, with or without a trailing slash: `batch/` or `batch` covers everything under it, including subdirectories.

A path is **not** a string prefix: `cleanup` does not cover `cleanup_database.pl`, and `batch` does not cover `batch_evil.pl`. Matching is case-sensitive.

`allowed_hours` takes hours and ranges (`"2"`, `"0-5"`, `"0-5,22-23"`).

## Server-managed policy (for administrators)

If you run Koha for several libraries, or manage it with configuration management such as Ansible, you can set the script policy from a file on the server instead of leaving it to staff on the Configure page. The file uses the same schema as above and is the **policy of record**: staff can narrow it but never widen it.

1. Write the policy file somewhere the Koha instance user can read, but not write (so staff cannot alter it through the plugin):

   ```yaml
   # /etc/koha/plugins/crontab-script-policy.yaml
   scripts:
     - path: process_message_queue.pl
     - path: holds/holds_reminder.pl
     - path: cleanup_database.pl
       non_repeatable: true
       allowed_hours: "0-5"
       required_options: [sessions]
   ```

2. Point the plugin at it in the instance's `koha-conf.xml`, inside the `<config>` block, and restart Plack:

   ```xml
   <koha_plugin_crontab_script_policy>/etc/koha/plugins/crontab-script-policy.yaml</koha_plugin_crontab_script_policy>
   ```

How it combines with the library policy edited on the Configure page:

- **Scripts:** only scripts the server file lists can be scheduled. A script it doesn't list is refused no matter what the library policy says, and an empty or unconfigured library policy does *not* unlock everything (nor does it lock everything out: it inherits the server file). The library policy can only select a subset.
- **Unconfigured or empty library policy:** the server file applies as written. On install the plugin does not seed its own default list when a server file is configured, so there is nothing to narrow it.
- **Constraints:** `non_repeatable` and `required_options` set by the server file always apply, and the library policy can only add to them. `allowed_hours` can only be narrowed, to the hours both allow.
- **Directories:** an entry naming a directory (for example `batch/`) offers every script under it. Entries name scripts or directories, never a bare string prefix.
- **Selecting individual scripts under a directory:** if the server file lists `batch/`, the library policy can select `batch/nightly.pl` (or a narrower directory such as `batch/sub/`) from it. Any `non_repeatable`, `allowed_hours` and `required_options` on the server's directory entry apply to the scripts chosen under it.
- **The Configure page shows what the server permits:** with a server policy file, the script picker still lists every script, but the ones the server leaves out are shown in red and can't be selected, free typing is turned off, and a banner at the top of the page explains this. A saved selection the server no longer permits is flagged as ignored.
- **No restart needed for edits:** the file is read on every request, so changing it (an Ansible run, for instance) takes effect immediately. Only changing the `koha-conf.xml` setting needs a restart.

An Ansible sketch:

```yaml
- name: Crontab plugin script policy
  ansible.builtin.copy:
    dest: /etc/koha/plugins/crontab-script-policy.yaml
    owner: root
    group: "{{ koha_instance }}-koha"
    mode: "0640"
    content: |
      scripts:
      {% for script in crontab_plugin_scripts %}
        - path: {{ script.path }}
      {% if script.non_repeatable | default(false) %}
          non_repeatable: true
      {% endif %}
      {% endfor %}

- name: Point the plugin at it
  community.general.xml:
    path: "/etc/koha/sites/{{ koha_instance }}/koha-conf.xml"
    xpath: /yazgfs/config/koha_plugin_crontab_script_policy
    value: /etc/koha/plugins/crontab-script-policy.yaml
  notify: restart plack
```

## Environment variables

Jobs cannot set environment variables. In a crontab an environment line is not scoped to the job next to it: it stays in effect for every entry that follows it in the file, managed by this plugin or not, until it is set again. A "per-job" `MAILTO=` would silently redirect the output of every later job, and a `KOHA_CRON_PATH` or `PERL5OPT` could redirect or hijack every script that follows.

Set variables once, in the crontab header, where they are explicit. They are shown read-only on the plugin's page.

A job that already carries environment variables (from an older version, or a hand-edited crontab) keeps working, and the variables can be removed from the job's edit form, but none can be added or changed.

## koha-conf.xml Settings

This plugin can accept some settings stored in the koha configuration file, inside the `config` block.

### koha_plugin_crontab_cronfile

`<koha_plugin_crontab_cronfile>/etc/cron.d/koha-mylibrary</koha_plugin_crontab_cronfile>`
By default the plugin will use the Koha user's crontab. If this option is set, it will use this file instead.

### koha_plugin_crontab_script_policy

`<koha_plugin_crontab_script_policy>/etc/koha/plugins/crontab-script-policy.yaml</koha_plugin_crontab_script_policy>`
If set, points to a YAML file defining a server-enforced ceiling on which scripts may be scheduled and what scheduling constraints apply to them. The library's own Script Policy setting (configured via the Configure page) can only select a subset of what this file allows, can only tighten (never loosen) any `non_repeatable`/`allowed_hours` it sets, and can only add to (never remove from) any `required_options` it sets. If this option is not set, the library's Script Policy setting alone governs, as before.

## Security Considerations

**IMPORTANT**: This plugin executes shell commands with instance-level permissions. Please observe the following security best practices:

### What the script policy does and does not limit

The script policy limits **which scripts** can be scheduled, and can require options (`required_options`), restrict hours and prevent duplicate instances. It does **not** restrict the values of a script's arguments, and it is not a sandbox: an allowlisted script can do anything it can do, with any arguments, as the Koha user. Treat access to the plugin as equivalent to running the allowlisted scripts yourself. In particular:

- `runreport.pl` (in the defaults) runs any saved report and can email or SFTP its output (`--to`, `--from`, `--sftp-dest-id`), so it can read whatever a saved report can read.
- `cleanup_database.pl` deletes data by age, including Koha's action logs (`--logs`) and sessions. A job with a short retention shortens the audit trail, including the entries this plugin writes when logging is enabled.
- `gather_print_notices.pl` writes files to whatever directory it is given, anywhere the Koha user can write.

Remove any script from the policy that the people who can use the plugin shouldn't be able to use this way, and keep the permission to change the crontab (below) tight.

### Permission Management

Who can do what is decided by Koha staff permissions, under *Plugins* on a staff member's permissions page:

- **View** needs Koha's own `plugins_admin` permission. It shows jobs, scripts, system entries and crontab versions, and lets the person download a backup. It changes nothing.
- **Change** also needs this plugin's `crontab_edit` permission, which the plugin adds when installed or upgraded. It allows adding, editing, migrating, enabling, disabling and deleting jobs and restoring a version. Holding `crontab_edit` without `plugins_admin` gives no access at all.
- Superlibrarians and staff with the whole *Plugins* permission can do both.
- `plugins_configure` opens the Configure page (script policy, logging, backup retention), which also lists everyone who can change the crontab. **Recommendation**: severely restrict `crontab_edit` and `plugins_configure` to your most trusted administrators.

The same checks apply to the REST API, not just the page.

**Upgrading from a version with the user allowlist:** the allowlist setting is replaced by `crontab_edit`. Staff on the allowlist are granted it. If the allowlist was empty (every `plugins_admin` holder could change jobs) those staff are granted it, so nobody loses access. The unused `koha_plugin_crontab_user_allowlist` option in `koha-conf.xml` never had any effect and is removed from this document. Review who holds `crontab_edit` on the Configure page after upgrading.

### Additional Security Measures

- **Grant `crontab_edit` sparingly**; most staff who only need to see the schedule need `plugins_admin` alone
- **Use the command allowlist** to define which scripts and commands are permitted to run
- **Use absolute paths** for all commands (e.g., `/usr/bin/perl /path/to/script.pl`)
- **Regular audits**: Review configured jobs periodically to ensure no unauthorized commands are present
- **Monitor logs**: Check `cron_manager.log` for suspicious activity

# Installation

## Enable the plugin system

To set up the Koha plugin system you must first make some changes to your install.

- Change `<enable_plugins>0<enable_plugins>` to `<enable_plugins>1</enable_plugins>` in your koha-conf.xml file
- Confirm that the path to `<pluginsdir>` exists, is correct, and is writable by the web server
- Add the pluginsdir to your apache PERL5LIB paths and koha-plack startup scripts PERL5LIB
- Restart your webserver

Once set up is complete you will need to alter your UseKohaPlugins system preference.

## Dependencies

This plugin requires **Koha 25.05 or later**.

This plugin has **no external dependencies**. All required modules (Config::Crontab, UUID) are either bundled with the plugin or already available in Koha core.

## Download and install the plugin

The latest releases of this plugin can be obtained from the [release page](https://github.com/openfifth/koha-plugin-crontab/releases) where you can download the relevant \*.kpz file

## Development

Setup, testing and the release process are documented in [DEVELOPMENT.md](DEVELOPMENT.md).

## License

This plugin is licensed under the [GNU Affero General Public License, version 3 or any later version](LICENSE) (`AGPL-3.0-or-later`). Each source file carries an `SPDX-License-Identifier` header stating this.

The bundled copy of [Config::Crontab](https://metacpan.org/pod/Config::Crontab) in `Koha/Plugin/Com/OpenFifth/Crontab/lib` is by Scott Wiersdorf and is distributed under the same terms as Perl itself; it keeps its own licence notice.
