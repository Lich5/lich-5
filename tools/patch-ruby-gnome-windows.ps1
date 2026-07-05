#!/usr/bin/env pwsh
#
# Ruby4Lich5 -- ruby-gnome in-place patches (Windows)
# ------------------------------------------------------------------------------
# Applies our known local fixes to the INSTALLED glib2 / gobject-introspection
# gems, recompiles each native extension in place, and swaps the loaded
# shared object. The rest of the ruby-gnome stack (gtk3, gdk3, pango, etc.)
# picks up the patched behavior at runtime -- no rebuild of the other gems
# needed.
#
#   1. glib2 -- GC/property-retention fix (cache-ruby-property-setter-values).
#      Patches ext/glib2/rbgobj_object.c.
#   2. gobject-introspection -- GC.compact safety fix for boxed/object class
#      converters (Gdk::Event, Pango::Attribute, etc.). Those converters used
#      to cache a Ruby Proc as a raw VALUE inside a plain g_malloc'd struct,
#      invisible to Ruby's GC. GC.compact can relocate that Proc without
#      anything updating the cached pointer, leaving it dangling; the next
#      boxed/object conversion through it then calls rb_funcall on stale
#      memory and crashes (access violation) -- this is what MemoryReleaser's
#      periodic GC.compact call was triggering roughly every 15 minutes.
#      Patches ext/gobject-introspection/rb-gi-loader.c, rooting each
#      converter Proc via rb_gc_register_address (released with
#      rb_gc_unregister_address when a converter entry is replaced) instead
#      of caching a raw, GC-invisible reference, and removing the now-dead
#      protection-array machinery.
#
# Each patch is independent, anchor-verified, and idempotent -- you can lose
# either fix (e.g. a `gem install` that reverts one gem to stock) and re-run
# this script to restore both.
#
# Uses whatever `ruby`/`gem` currently resolve on PATH -- no version
# juggling, just run it. (Targets the GEM versions below, not a ruby.)
# Requires an already-installed MSYS2/MinGW toolchain -- this script
# DETECTS one (the Ruby4Lich5 installer's vendored MSYS2, or a RubyInstaller
# DevKit install), it does not install one. Windows only (macOS:
# patch-ruby-gnome-macos.sh, Linux: patch-ruby-gnome-linux.sh).
#
# Short-lived: intended to bridge until both fixes are accepted upstream in
# GNOME. Caveat: a later `gem install glib2 -v <ver>` (or
# gobject-introspection) reverts that gem to stock -- just re-run this
# script. Revert deliberately: gem install <gem> -v <ver> --force
# ------------------------------------------------------------------------------

param(
    [string]$Glib2Version = $(if ($env:GLIB2_VERSION) { $env:GLIB2_VERSION } else { '4.3.6' }),
    [string]$GiVersion    = $(if ($env:GOBJECT_INTROSPECTION_VERSION) { $env:GOBJECT_INTROSPECTION_VERSION } else { '4.3.6' })
)

$ErrorActionPreference = 'Stop'

$PatchMarkGlib2 = 'G_CHILD_SET(rb_object'
$PatchMarkGi    = 'rb_gc_register_address(&data->rb_converter)'

$LogDir = Join-Path $env:LOCALAPPDATA 'Ruby4Lich5\Logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$Log = Join-Path $LogDir ("ruby-gnome-patch-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))

function Write-Log {
    param([string]$Message)
    $line = "{0}  {1}" -f (Get-Date -Format 'HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -Path $Log -Value $line
}
function Write-Section { param([string]$Message) Write-Log ''; Write-Log "== $Message ==" }
function Fail { param([string]$Message) Write-Log "ERROR: $Message"; exit 1 }

# --- Locate an already-installed MSYS2/MinGW toolchain (detect, don't install) --
#
# Unlike Homebrew (macOS) or a distro package manager (Linux), there's no
# single canonical place MSYS2 lives on Windows. Two real layouts we know
# about, checked in order:
#   1. The Ruby4Lich5 installer's own vendored MSYS2 (full build minus docs
#      and Python/Perl), a fixed, known path. This is the layout actually
#      exercised by the scratch CI workflow that validated this script's
#      patch logic on real Windows -- the one candidate we have direct
#      evidence for.
#   2. RI_DEVKIT, set by RubyInstaller's own "MSYS2 and development
#      toolchain" component when present. Plausible for any RubyInstaller
#      user, not just Ruby4Lich5 installs, but not independently verified
#      here -- if this candidate is wrong for some install layout, the
#      pacman.exe existence check below will just fall through cleanly to
#      the "not found" error rather than silently using a broken path.
function Find-Msys2Root {
    $candidates = @('C:\Ruby4Lich5\msys64')
    if ($env:RI_DEVKIT) { $candidates += $env:RI_DEVKIT }

    foreach ($c in $candidates) {
        if ($c -and (Test-Path (Join-Path $c 'usr\bin\pacman.exe'))) { return $c }
    }
    return $null
}

# --- shared: locate an installed gem's source dir, recompile, swap the loaded .so
function Invoke-RecompileAndSwap {
    param([string]$GemName, [string]$GemVersion, [string]$ExtDir, [string]$SoBasename, [string]$SanitizedPath)

    Write-Section "Recompile $GemName extension"
    Push-Location $ExtDir
    try {
        $env:Path = $SanitizedPath
        ruby extconf.rb
        if ($LASTEXITCODE -ne 0) { Fail "$GemName extconf.rb failed (full output above)." }
        make
        if ($LASTEXITCODE -ne 0) { Fail "$GemName make failed (full output above)." }
        if (!(Test-Path $SoBasename)) { Fail "$SoBasename not produced." }
        Write-Log "compiled $ExtDir\$SoBasename"
    } finally {
        Pop-Location
    }

    Write-Section "Install patched $GemName bundle"
    $loaded = (ruby -e "require '$GemName'; puts `$LOADED_FEATURES.grep(/$([regex]::Escape($SoBasename))\z/).first")
    if (!$loaded) { Fail "could not resolve the loaded $SoBasename path." }
    Write-Log "loaded bundle $loaded"
    Copy-Item -Path (Join-Path $ExtDir $SoBasename) -Destination $loaded -Force
    Write-Log "patched $GemName bundle installed"
}

# --- patch 1: glib2 (property-retention fix) -----------------------------------
function Invoke-PatchGlib2 {
    param([string]$SanitizedPath)

    Write-Section "Locate glib2 $Glib2Version"
    $gemDir = (ruby -e "puts Gem::Specification.find_by_name('glib2','=$Glib2Version').gem_dir" 2>$null)
    if (!$gemDir) { Fail "glib2 $Glib2Version not installed under this ruby.  Install:  gem install gtk3 -v $Glib2Version" }
    Write-Log "gem dir $gemDir"
    $src = Join-Path $gemDir 'ext\glib2\rbgobj_object.c'
    if (!(Test-Path $src)) { Fail "source not found: $src" }

    Write-Section 'Patch glib2 source'
    $patchScript = @'
p = ARGV[0]; s = File.read(p)
if s.include?("G_CHILD_SET(rb_object"); puts "already patched (source)"; exit 0; end
old = "    rb_funcall(GOBJ2RVAL(object), ruby_setter, 1, GVAL2RVAL(value));"
n = s.scan(old).size
abort("anchor not found/unique (count=#{n}); glib2 version mismatch?") unless n == 1
new = ["    {",
"        VALUE rb_object = GOBJ2RVAL(object);",
"        VALUE rb_value = GVAL2RVAL(value);",
"        rb_funcall(rb_object, ruby_setter, 1, rb_value);",
"        if (G_TYPE_IS_OBJECT(G_PARAM_SPEC_VALUE_TYPE(pspec))) {",
"            G_CHILD_SET(rb_object, rb_intern(g_param_spec_get_name(pspec)), rb_value);",
"        }",
"    }"].join("\n")
File.write(p, s.sub(old, new)); puts "patched source"
'@
    $tmp = Join-Path $env:TEMP 'ruby4lich5_patch_glib2.rb'
    Set-Content -Path $tmp -Value $patchScript -Encoding utf8
    ruby $tmp $src
    if ($LASTEXITCODE -ne 0) { Fail 'glib2 patch step failed (see above).' }
    if (!(Select-String -Path $src -Pattern ([regex]::Escape($PatchMarkGlib2)) -Quiet)) {
        Fail 'glib2 patch marker absent after patch.'
    }
    Write-Log 'glib2 patch present in source'

    Invoke-RecompileAndSwap -GemName 'glib2' -GemVersion $Glib2Version -ExtDir (Join-Path $gemDir 'ext\glib2') -SoBasename 'glib2.so' -SanitizedPath $SanitizedPath
}

# --- patch 2: gobject-introspection (GC.compact converter-rooting fix) ---------
function Invoke-PatchGobjectIntrospection {
    param([string]$SanitizedPath)

    Write-Section "Locate gobject-introspection $GiVersion"
    $gemDir = (ruby -e "puts Gem::Specification.find_by_name('gobject-introspection','=$GiVersion').gem_dir" 2>$null)
    if (!$gemDir) { Fail "gobject-introspection $GiVersion not installed under this ruby.  Install:  gem install gtk3 -v $GiVersion" }
    Write-Log "gem dir $gemDir"
    $src = Join-Path $gemDir 'ext\gobject-introspection\rb-gi-loader.c'
    if (!(Test-Path $src)) { Fail "source not found: $src" }

    Write-Section 'Patch gobject-introspection source'
    $patchScript = @'
p = ARGV[0]; s = File.read(p)
if s.include?("rb_gc_register_address(&data->rb_converter)")
  puts "already patched (source)"; exit 0
end

def apply!(s, old, new, want)
  n = s.scan(old).size
  abort("anchor count=#{n} (expected #{want}); gobject-introspection version mismatch? #{old[0, 60].inspect}") unless n == want
  want == 1 ? s.sub(old, new) : s.gsub(old, new)
end

boxed_comment = [
  "    /* Root the converter Proc via the address of its storage, tied to this",
  "     * entry's lifetime. It was previously cached as a bare VALUE in this",
  "     * g_malloc'd struct, invisible to the GC, so GC.compact could invalidate",
  "     * the cached reference and the next conversion would call rb_funcall on",
  "     * stale memory. rb_gc_register_address keeps the reference valid across",
  "     * GC and compaction; the matching rb_gc_unregister_address in the free",
  "     * callback releases the Proc when this converter entry is replaced. */",
  "    rb_gc_register_address(&data->rb_converter);\n",
].join("\n")
object_comment =
  "    /* See rg_s_register_boxed_class_converter. */\n" \
  "    rb_gc_register_address(&data->rb_converter);\n"

s = apply!(s,
  "static const gchar *boxed_class_converters_name = \"@@boxed_class_converters\";\n" \
  "static const gchar *object_class_converters_name = \"@@object_class_converters\";\n",
  "", 1)
s = apply!(s, "    VALUE rb_converters;\n", "", 2)
s = apply!(s,
  "    rb_ary_delete(data->rb_converters, data->rb_converter);\n",
  "    rb_gc_unregister_address(&data->rb_converter);\n", 2)
s = apply!(s, "    VALUE boxed_class_converters;\n", "", 1)
s = apply!(s,
  "    boxed_class_converters = rb_cv_get(klass, boxed_class_converters_name);\n" \
  "    rb_ary_push(boxed_class_converters, data->rb_converter);\n",
  boxed_comment, 1)
s = apply!(s, "    VALUE object_class_converters;\n", "", 1)
s = apply!(s,
  "    object_class_converters = rb_cv_get(klass, object_class_converters_name);\n" \
  "    rb_ary_push(object_class_converters, data->rb_converter);\n",
  object_comment, 1)
s = apply!(s,
  "    rb_cv_set(RG_TARGET_NAMESPACE, boxed_class_converters_name, rb_ary_new());\n" \
  "    rb_cv_set(RG_TARGET_NAMESPACE, object_class_converters_name, rb_ary_new());\n",
  "", 1)
s = s.gsub(/\n\n\n+/, "\n\n")

File.write(p, s)
puts "patched source (register_address + cleanup applied)"
'@
    $tmp = Join-Path $env:TEMP 'ruby4lich5_patch_gi.rb'
    Set-Content -Path $tmp -Value $patchScript -Encoding utf8
    ruby $tmp $src
    if ($LASTEXITCODE -ne 0) { Fail 'gobject-introspection patch step failed (see above).' }
    if (!(Select-String -Path $src -Pattern ([regex]::Escape($PatchMarkGi)) -Quiet)) {
        Fail 'gobject-introspection patch marker absent after patch.'
    }
    Write-Log 'gobject-introspection patch present in source'

    Invoke-RecompileAndSwap -GemName 'gobject-introspection' -GemVersion $GiVersion -ExtDir (Join-Path $gemDir 'ext\gobject-introspection') -SoBasename 'gobject_introspection.so' -SanitizedPath $SanitizedPath
}

function Invoke-Run {
    Write-Log "Ruby4Lich5 ruby-gnome patches (Windows) -- glib2 $Glib2Version, gobject-introspection $GiVersion"

    if (-not $IsWindows -and $env:OS -notmatch 'Windows') { Fail 'Windows only.' }

    # --- environment / instrumentation -----------------------------------------
    Write-Section 'Environment'
    Write-Log ("ruby     " + (ruby -v 2>&1))
    Write-Log ("gem home " + (gem env home 2>$null))

    # --- toolchain --------------------------------------------------------------
    Write-Section 'MSYS2/MinGW toolchain'
    $msys = Find-Msys2Root
    if (!$msys) {
        Fail ('Could not find an installed MSYS2 toolchain. Checked: C:\Ruby4Lich5\msys64 and $env:RI_DEVKIT. ' +
              'Install the Ruby4Lich5 installer (which vendors MSYS2), or a RubyInstaller build with the ' +
              '"MSYS2 and development toolchain" component, then re-run this script.')
    }
    Write-Log "MSYS2 root: $msys"

    $gcc  = Join-Path $msys 'ucrt64\bin\gcc.exe'
    $pkgc = Join-Path $msys 'ucrt64\bin\pkg-config.exe'
    if (!(Test-Path $gcc))  { Fail "vendored gcc not found at $gcc." }
    if (!(Test-Path $pkgc)) { Fail "vendored pkg-config not found at $pkgc." }
    Write-Log ("compiler   " + (& $gcc --version | Select-Object -First 1))
    Write-Log ("pkg-config " + (& $pkgc --version))

    # Sanitized PATH: vendored MSYS2 first, so its gcc/make/pkg-config win over
    # any other toolchain (Strawberry, a different MSYS2, RubyInstaller's own
    # bundled DevKit MSYS2 if this isn't it) that might also be on PATH.
    $orig = $env:Path -split ';'
    $filtered = $orig | Where-Object {
        $_ -and
        ($_ -notlike '*\Ruby\*\x64\msys64\*') -and
        ($_ -ne 'C:\mingw64\bin') -and
        ($_ -notmatch '^C:\\Strawberry(\\|$)')
    }
    $sanitizedPath = (@("$msys\ucrt64\bin", "$msys\usr\bin") + $filtered) -join ';'
    $env:Path = $sanitizedPath
    $env:CC = $gcc
    $env:PKG_CONFIG = $pkgc
    $env:PKG_CONFIG_PATH = "$msys\ucrt64\lib\pkgconfig;$msys\lib\pkgconfig"
    $env:RI_DEVKIT = ''

    Write-Section 'System libraries (pkg-config --modversion)'
    $missing = $false
    foreach ($lib in @('glib-2.0', 'gobject-2.0', 'gobject-introspection-1.0', 'gtk+-3.0', 'cairo', 'pango')) {
        cmd /c "`"$pkgc`" --print-errors --exists $lib" 2>$null
        if ($LASTEXITCODE -eq 0) {
            Write-Log "  $lib = $(& $pkgc --modversion $lib)"
        } else {
            Write-Log "  $lib = MISSING"
            $missing = $true
        }
    }
    if ($missing) {
        Fail ('Missing system libraries. Install:  pacman -S --needed mingw-w64-ucrt-x86_64-gcc ' +
              'mingw-w64-ucrt-x86_64-make mingw-w64-ucrt-x86_64-pkgconf ' +
              'mingw-w64-ucrt-x86_64-gobject-introspection mingw-w64-ucrt-x86_64-gtk3  (via the vendored MSYS2''s pacman.exe)')
    }

    Invoke-PatchGlib2 -SanitizedPath $sanitizedPath
    Invoke-PatchGobjectIntrospection -SanitizedPath $sanitizedPath

    # --- verify -----------------------------------------------------------------
    Write-Section 'Verify'
    ruby -e "require 'glib2'; require 'gobject-introspection'; require 'gtk3'; puts 'load OK: ' + RUBY_DESCRIPTION"
    if ($LASTEXITCODE -ne 0) { Fail 'stack failed to load after patching.' }

    Write-Section 'Done'
    Write-Log "glib2 $Glib2Version + gobject-introspection $GiVersion patched + loaded."
}

try {
    Invoke-Run
    Write-Host ''
    Write-Host "Done.  Log: $Log"
    exit 0
} catch {
    Write-Host ''
    Write-Host 'Failed.  Please share this log:'
    Write-Host "   $Log"
    Write-Host "Error: $_"
    exit 1
}
