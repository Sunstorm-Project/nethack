PKG_CODE="SSTnhack"
VERSION="3.6.7"
URL="https://www.nethack.org/download/3.6.7/nethack-367-src.tgz"
SHA256="98cf67df6debf9668a61745aa84c09bcab362e5d33f5b944ec5155d44d2aacb2"

build_nethack() {
    banner "Building: nethack ${VERSION}"
    local staging_destination="${STAGING}/nethack"
    # Tarball extracts to NetHack-3.6.7 (capital N and H).
    local source_directory="${WORK}/NetHack-3.6.7"
    rm -rf "$staging_destination" "${source_directory}"

    ensure_deps nethack

    download "${URL}" "${SOURCES}/nethack-367-src.tgz"
    verify_sha256 "${SOURCES}/nethack-367-src.tgz" "${SHA256}"
    cd "$WORK" && tar xf "${SOURCES}/nethack-367-src.tgz"

    cd "${source_directory}"

    # NetHack uses a custom build system with hints files.
    # CPPFLAGS folded into CFLAGS/MYCFLAGS throughout because nethack's
    # Makefiles have no separate CPPFLAGS concept.
    # Run the Unix setup script to generate Makefiles from hints.
    log "  Running NetHack setup script..."
    sh sys/unix/setup.sh sys/unix/hints/linux

    local nethack_prefix="${PREFIX}"
    local nethack_hackdir="${PREFIX}/share/nethack"

    # Patch the top-level Makefile for cross-compilation paths
    log "  Patching Makefiles for cross-compilation..."
    sed -i "s|^PREFIX=.*|PREFIX=${nethack_prefix}|" Makefile
    sed -i "s|^HACKDIR=.*|HACKDIR=${nethack_hackdir}|" Makefile
    # src/Makefile has its own PREFIX/HACKDIR that get baked into the
    # binary via `-DHACKDIR=\"$(HACKDIR)\"` in the default CFLAGS. The
    # hints template defaults to `PREFIX=$(wildcard ~)/nh/install`,
    # which on the build host expands to `/root/nh/install` — the
    # shipped binary then chdir's there at startup and bails with
    # `Cannot chdir to /root/nh/install/games/lib/nethackdir` on the
    # Solaris target.  Rewrite both lines so the embedded HACKDIR
    # matches where pkg_staging actually installs the dat/ files.
    sed -i "s|^PREFIX=.*|PREFIX=${nethack_prefix}|" src/Makefile
    sed -i "s|^HACKDIR=.*|HACKDIR=${nethack_hackdir}|" src/Makefile

    # Patch src/Makefile to use cross-compiler and flags.
    # NetHack's hints-generated Makefile uses CFLAGS= then CFLAGS+= for
    # feature defines (-DDLB, -DHACKDIR, etc.) and -I../include.  We only
    # replace the base CFLAGS= line so the += appends are preserved —
    # including the essential -I../include for nethack's own headers.
    # UPSTREAM BUG (nethack 3.6.7): sys/unix/hints/linux contributes no
    # `CC=` line to the generated src/Makefile or util/Makefile, so the
    # `s|^CC=.*|...|` substitution is a no-op and make falls back to the
    # implicit default `CC=cc`. The host `cc` then receives our exported
    # COMMON_CFLAGS (-mcpu=v8 -mno-fsmuld …) and dies with
    # "unrecognized command-line option '-mno-fsmuld'".
    # Fix: rewrite the `ACTUAL_CC := $(CC)` line that the hints template
    # *does* emit (src/Makefile:472, util/Makefile:216) so the cross
    # compiler is captured before the verbose-mode CC reassignment runs.
    # Remove when nethack's hints templates set `CC=` explicitly.
    # src/Makefile only — util/Makefile intentionally left at the
    # hints-generated default (implicit CC=cc, host CFLAGS). Its
    # makedefs/dgn_comp/lev_comp are HOST tools that generate source
    # files at build time; they must run on Linux, not on SPARC. The
    # explicit host-side compile a few lines below is the canonical
    # build path for them.
    sed -i "s|^ACTUAL_CC := .*|ACTUAL_CC := ${CC}|" src/Makefile
    sed -i "s|^CFLAGS=.*|CFLAGS=${COMMON_CFLAGS} ${COMMON_CPPFLAGS} -I../include -DNOTPARMDECL|" src/Makefile
    sed -i "s|^LFLAGS=.*|LFLAGS=${COMMON_LDFLAGS} ${COMMON_LIBS}|" src/Makefile
    sed -i "s|^LINK=.*|LINK=${CC}|" src/Makefile

    # Disable curses graphics — we only have ncurses, not the separate
    # curses window port that nethack's CURSES_GRAPHICS requires.
    # Force TTY-only window system.
    sed -i 's|^WINSRC *=.*|WINSRC = $(WINTTYSRC)|' src/Makefile
    sed -i 's|^WINOBJ *=.*|WINOBJ = $(WINTTYOBJ)|' src/Makefile
    sed -i 's|^WINLIB *=.*|WINLIB = -lncurses|' src/Makefile
    sed -i '/^CFLAGS+=-DCURSES_GRAPHICS/d' src/Makefile

    # NetHack needs to run makedefs and other host tools during the build.
    # For cross-compilation, we first build the utility programs natively,
    # then swap in the cross-compiler for the main build.
    # Build host-side utilities first with the system compiler.
    # makedefs links against monst.c + objects.c (HOBJ in util/Makefile);
    # without them you get undefined references to mons/objects/obj_descr/
    # monst_init/objects_init at link time. Compile monst.c and objects.c
    # with the host CC too so we get x86 host objects to link against
    # rather than relying on the cross-compiled SPARC ones (which would
    # be wrong-arch for the host link).
    # NetHack 3.6.7 source tree layout for the three host utilities:
    #   makedefs  ← util/makedefs.c        + src/monst.c + src/objects.c
    #   dgn_comp  ← util/dgn_main.c        + sys/share/dgn_comp.c + sys/share/dgn_lex.c
    #   lev_comp  ← util/lev_main.c        + sys/share/lev_comp.c + sys/share/lev_lex.c
    # The flex/yacc-generated dgn_lex.c / lev_comp.c / lev_lex.c live
    # in sys/share so they ship pre-generated and no host bison/flex is
    # required. Compile each with the host CC.
    # NetHack 3.6.7 source tree layout for host utilities (verified
    # from upstream tarball):
    #   makedefs ← util/makedefs.c + src/monst.c + src/objects.c
    #   dgn_comp ← util/dgn_main.c + util/dgn_yacc.c + util/dgn_lex.c
    #   lev_comp ← util/lev_main.c + util/lev_yacc.c + util/lev_lex.c
    # The yacc/lex outputs ship pre-generated in util/. Build order
    # matters: makedefs must run BEFORE dgn_comp/lev_comp because
    # those .c files include pm.h which makedefs generates.
    log "  Building NetHack host utility 1/3: makedefs..."
    (
        set -e
        if command -v cc >/dev/null 2>&1; then
            host_cc=cc
        elif command -v gcc >/dev/null 2>&1; then
            host_cc=gcc
        else
            echo "nethack: no host C compiler found" >&2
            exit 1
        fi
        # -static: the make sub-process that invokes ./makedefs runs in
        # a restricted mount (build sandbox) that may not include
        # /lib64/ld-linux-x86-64.so.2.  Dynamic exec then fails with
        # "No such file or directory" (kernel's ENOENT for missing
        # interpreter, not the binary itself).  Static link eliminates
        # the dynamic-loader dependency.
        host_cflags="-static -I include -DUSE_OLDARGS -DDLB"
        ${host_cc} ${host_cflags} -c src/monst.c   -o src/monst.host.o
        ${host_cc} ${host_cflags} -c src/objects.c -o src/objects.host.o
        ${host_cc} ${host_cflags} -o util/makedefs \
            util/makedefs.c src/monst.host.o src/objects.host.o
    ) || { log "  nethack makedefs build FAILED"; return 1; }
    [ -x util/makedefs ] || { log "  util/makedefs missing"; return 1; }

    # Generate headers via makedefs (run from util/ — writes to ../include/
    # and ../src/).
    #   -o = include/onames.h
    #   -p = include/pm.h
    #   -m = src/monstr.c
    #   -v = include/vis_tab.h + include/date.h + dat/options
    #   -z = src/vis_tab.c (needed by src/ compile — invoked as <builtin>
    #        rule "vis_tab.o: vis_tab.c" that includes the generated .c)
    log "  Generating NetHack headers via makedefs (from util/)..."
    (cd util && ./makedefs -o && ./makedefs -p && ./makedefs -m \
               && ./makedefs -v && ./makedefs -z) \
        || { log "  nethack makedefs header generation FAILED"; return 1; }

    # Per sys/unix/Makefile.utl:
    #   DGNCOMPOBJS = dgn_yacc.o dgn_lex.o dgn_main.o $(OALLOC)
    #   SPLEVOBJS   = lev_yacc.o lev_lex.o lev_main.o $(OALLOC) $(ONAMING)
    #   OALLOC      = src/alloc.o util/panic.o
    #   ONAMING     = src/drawing.o src/decl.o src/monst.o src/objects.o
    log "  Building NetHack host utility 2/3: dgn_comp..."
    (
        set -e
        host_cc=$(command -v cc 2>/dev/null || command -v gcc)
        # -static: the make sub-process that invokes ./makedefs runs in
        # a restricted mount (build sandbox) that may not include
        # /lib64/ld-linux-x86-64.so.2.  Dynamic exec then fails with
        # "No such file or directory" (kernel's ENOENT for missing
        # interpreter, not the binary itself).  Static link eliminates
        # the dynamic-loader dependency.
        host_cflags="-static -I include -DUSE_OLDARGS -DDLB"
        ${host_cc} ${host_cflags} -o util/dgn_comp \
            util/dgn_main.c sys/share/dgn_yacc.c sys/share/dgn_lex.c \
            src/alloc.c util/panic.c
    ) || { log "  nethack dgn_comp build FAILED"; return 1; }
    [ -x util/dgn_comp ] || { log "  util/dgn_comp missing"; return 1; }

    log "  Building NetHack host utility 3/3: lev_comp..."
    (
        set -e
        host_cc=$(command -v cc 2>/dev/null || command -v gcc)
        # -static: the make sub-process that invokes ./makedefs runs in
        # a restricted mount (build sandbox) that may not include
        # /lib64/ld-linux-x86-64.so.2.  Dynamic exec then fails with
        # "No such file or directory" (kernel's ENOENT for missing
        # interpreter, not the binary itself).  Static link eliminates
        # the dynamic-loader dependency.
        host_cflags="-static -I include -DUSE_OLDARGS -DDLB"
        ${host_cc} ${host_cflags} -o util/lev_comp \
            util/lev_main.c sys/share/lev_yacc.c sys/share/lev_lex.c \
            src/alloc.c util/panic.c \
            src/drawing.c src/decl.c src/monst.host.o src/objects.host.o
    ) || { log "  nethack lev_comp build FAILED"; return 1; }
    [ -x util/lev_comp ] || { log "  util/lev_comp missing"; return 1; }

    # Pre-generate runtime data files via makedefs (run from dat/ —
    # reads dat/*.txt/.base/.fal/.tru sources, writes dat/data, rumors,
    # quest.dat, oracles, engrave, epitaph, bogusmon, dungeon.pdf).
    # Per sys/unix/Makefile.dat:
    #   -d = dat/data (from data.base)
    #   -r = dat/rumors (from rumors.tru + rumors.fal)
    #   -q = dat/quest.dat (from quest.txt)
    #   -h = dat/oracles (from oracles.txt)
    #   -s = dat/engrave, dat/epitaph, dat/bogusmon (from .txt)
    #   -e = dat/dungeon.pdf (preprocessed from dungeon.def)
    #
    # Important: dgn_comp requires a .pdf extension input, which is
    # makedefs -e's output.  dungeon.def is the cpp-macro SOURCE file,
    # NOT dgn_comp input.
    log "  Pre-generating dat/ runtime files via makedefs (from dat/)..."
    (cd dat && for flag in d r q h s e; do
        ../util/makedefs "-${flag}" || { echo "makedefs -${flag} failed" >&2; exit 1; }
    done) || { log "  nethack makedefs dat/ generation FAILED"; return 1; }

    # Pre-generate dat/dungeon from dungeon.pdf using host dgn_comp.
    log "  Pre-generating dat/dungeon via host dgn_comp..."
    [ -f dat/dungeon.pdf ] \
        || { log "  nethack: dat/dungeon.pdf missing after makedefs -e"; return 1; }
    (cd dat && ../util/dgn_comp dungeon.pdf) \
        || { log "  nethack dgn_comp dungeon generation FAILED"; return 1; }

    # Pre-generate all dat/*.lev from dat/*.des using host lev_comp.
    log "  Pre-generating dat/*.lev via host lev_comp..."
    if ls dat/*.des >/dev/null 2>&1; then
        (cd dat && for des_file in *.des; do
            ../util/lev_comp "${des_file}" || exit 1
        done) || { log "  nethack lev_comp level-file generation FAILED"; return 1; }
    else
        log "  WARNING: no dat/*.des found — skipping lev_comp pre-run"
    fi

    # We've already run the host utilities to generate every header
    # and data file nethack needs.  Now we need to prevent the main
    # make from running them again during the cross-compile phase.
    #
    # Prior approach (future-dating with `touch -t 203501010000`) was
    # broken: GNU make warns on future mtimes and re-fires recipes as
    # a safety behavior, and Docker overlay2 returns ENOENT on exec
    # for statically-linked host binaries that have been touch-to-
    # future-dated (stale dentry cache in the overlay copy-up).
    #
    # Clean fix: replace the three host binaries with no-op shell
    # scripts AFTER we've used them.  Shell scripts always exec
    # successfully (the /bin/sh interpreter is always available),
    # they do nothing, and the pre-generated output files remain
    # intact since the recipe produces no output.
    for host_util in makedefs dgn_comp lev_comp; do
        rm -f "util/${host_util}"
        cat > "util/${host_util}" <<'NOOP_STUB'
#!/bin/sh
# No-op stub: real host utility already ran and generated all files.
# This stub exists only to satisfy make's "prerequisite must exist"
# check without actually overwriting the pre-generated headers.
exit 0
NOOP_STUB
        chmod +x "util/${host_util}"
    done
    # UPSTREAM BUG (nethack 3.6.7): util/Makefile declares makedefs/
    # dgn_comp/lev_comp with dependencies on src/monst.o + src/objects.o
    # (via $(HOBJ)).  Even though we've replaced the binaries with
    # no-op scripts, we still need to neuter the target rules so make
    # doesn't try to RECOMPILE the binaries from sources (which would
    # pull in SPARC-cross-compiled .o files into an x86 link, failing
    # with 'relocations in generic ELF').  Use GNU sed's N command to
    # pull the target line and recipe line into pattern space, then
    # collapse to a single empty-recipe rule.
    if [ -f util/Makefile ]; then
        for target in makedefs dgn_comp lev_comp; do
            sed -i -E "/^${target}:[[:space:]]/{N; s|.*\\n.*|${target}: ;|}" util/Makefile
        done
        # Also delete every tab-indented recipe line that invokes a host
        # util.  Docker overlay2 sporadically returns ENOENT on exec of
        # files we've just created in the container (stale dentry cache
        # in the overlay copy-up).  Even with no-op shell-script stubs
        # in place, make's exec of `./makedefs -o` fails with "./makedefs:
        # No such file or directory" — diagnostic shows the file IS there
        # (218 bytes, rwxr-xr-x) but exec() returns ENOENT.
        #
        # The belt-and-braces fix: DELETE the recipe lines so make has
        # nothing to exec.  Since we pre-generated every output file
        # (headers, data, rumors, dungeon.pdf, .lev) above, empty-recipe
        # rules are safe — make sees the target file exists and treats
        # it as up-to-date regardless of prerequisite mtimes.
        sed -i '/^\t.*\.\/makedefs/d; /^\t.*\.\/dgn_comp/d; /^\t.*\.\/lev_comp/d' util/Makefile
    fi
    # Top-level Makefile's `../util/makedefs:` rules invoke sub-makes
    # into util/ that would try to relink the binaries.  Neuter them.
    if [ -f Makefile ]; then
        for target in makedefs dgn_comp lev_comp; do
            sed -i -E "\\|^\\.\\./util/${target}:[[:space:]]|{N; s|.*\\n.*|../util/${target}: ;|}" Makefile
        done
    fi
    # dat/Makefile has rules that invoke host utilities in its recipes.
    # Delete recipe lines that exec them (dgn_comp, lev_comp, makedefs)
    # since we pre-generated every dat/ output file above.
    if [ -f dat/Makefile ]; then
        sed -i '/^\t.*\.\.\/util\/makedefs/d; /^\t.*\.\.\/util\/dgn_comp/d; /^\t.*\.\.\/util\/lev_comp/d' dat/Makefile
    fi
    # UPSTREAM BUG (nethack 3.6.7): src/Makefile has two "force rebuild"
    # recipe lines — `@rm -f $(MAKEDEFS)` after the monst.o rule
    # (src/Makefile:658) and after the objects.o rule (src/Makefile:662).
    # These delete ../util/makedefs every time those objects compile,
    # which annihilates our no-op stub mid-build.  Shortly afterwards
    # src/Makefile:739 tries to exec `../util/makedefs -v` to regenerate
    # ../include/date.h and fails with ENOENT (`make[1]: ../util/makedefs:
    # No such file or directory`), aborting the build.
    #
    # Fix: delete BOTH `@rm -f $(MAKEDEFS)` recipe lines AND the direct
    # `../util/makedefs -v` recipe (we pre-generated include/date.h via
    # the host makedefs, so the regeneration recipe is redundant anyway).
    # Use a single-tab anchor + `[[:space:]]` word boundary after
    # `makedefs` so we don't eat the two-tab-indented prerequisite
    # continuation line at src/Makefile:698 (`\t\t../util/makedefs.c …`
    # under $(MAKEDEFS)'s prereqs).  Also neuter dgn_comp / lev_comp
    # recipes for symmetry — src/Makefile doesn't have any today, but
    # cheap insurance against future upstream drift.
    if [ -f src/Makefile ]; then
        sed -i '/^\t@rm -f \$(MAKEDEFS)/d' src/Makefile
        sed -i '/^\t\.\.\/util\/makedefs[[:space:]]/d' src/Makefile
        sed -i '/^\t\.\.\/util\/dgn_comp[[:space:]]/d' src/Makefile
        sed -i '/^\t\.\.\/util\/lev_comp[[:space:]]/d' src/Makefile
    fi
    for gen_header in include/onames.h include/pm.h; do
        [ -f "${gen_header}" ] || { log "  nethack expected generated header missing: ${gen_header}"; return 1; }
    done

    # Now build the actual game with cross-compiler.
    # Do NOT pass CFLAGS/LFLAGS on the command line — GNU make command-line
    # variables override ALL Makefile assignments including +=, which would
    # lose the hints-generated feature defines and -I../include.
    # The sed patches above already set the correct base values.
    #
    # Diagnostic: verify host utility state before main make.
    log "  Host utility state before main make:"
    ls -la util/makedefs util/dgn_comp util/lev_comp 2>&1 | \
        sed 's/^/    /' || true
    log "  util/Makefile target rules after patching:"
    grep -B 0 -A 2 "^makedefs:\|^dgn_comp:\|^lev_comp:" util/Makefile | \
        head -15 | sed 's/^/    /' || true
    log "  Building NetHack (cross-compiled)..."
    logged_make "${LOGS}/nethack-make.log" -j1

    log "  Installing NetHack to staging..."
    # `make install` may fail if it depends on dat/ generation (which
    # requires dlb, another host utility we don't build).  Make it
    # non-fatal and always fall through to the manual install below
    # which explicitly copies every required file.
    logged_make "${LOGS}/nethack-install.log" install \
        PREFIX="${staging_destination}${nethack_prefix}" \
        HACKDIR="${staging_destination}${nethack_hackdir}" \
        SHELLDIR="${staging_destination}${nethack_prefix}/bin" \
        INSTDIR="${staging_destination}${nethack_hackdir}" \
        || log "  make install failed — using explicit manual install"

    # Manual install: always run, to guarantee binary + data are staged.
    log "  Performing manual install..."
    mkdir -p "${staging_destination}${nethack_prefix}/bin" \
             "${staging_destination}${nethack_hackdir}"

    # Copy the nethack binary (skip if already present from make install)
    if [ ! -f "${staging_destination}${nethack_hackdir}/nethack" ]; then
        [ -f src/nethack ] || { log "  FATAL: src/nethack binary not built"; return 1; }
        cp src/nethack "${staging_destination}${nethack_hackdir}/"
    fi

    # Launcher script at bin/ that execs the real binary in hackdir
    if [ ! -f "${staging_destination}${nethack_prefix}/bin/nethack" ]; then
        cat > "${staging_destination}${nethack_prefix}/bin/nethack" <<LAUNCHER
#!/bin/sh
exec ${nethack_hackdir}/nethack "\$@"
LAUNCHER
        chmod +x "${staging_destination}${nethack_prefix}/bin/nethack"
    fi

    # Copy sys/unix/sysconf — nethack was compiled with -DSYSCF which
    # makes it require a HACKDIR/sysconf at startup (early open, before
    # any menu).  Upstream's normal `make install` runs a POSTINSTALL
    # step that does `cp -n sys/unix/sysconf $(INSTDIR)/sysconf`, but
    # that target is short-circuited by the dlb failure above (install
    # chain: install → dofiles → dofiles-dlb → dlb fails).  Ship it
    # from the manual path.
    if [ -f sys/unix/sysconf ]; then
        cp sys/unix/sysconf "${staging_destination}${nethack_hackdir}/sysconf"
    fi
    # Copy every runtime file nethack needs from dat/.  The game loads
    # these individually from HACKDIR (DLB archive not used here since
    # we don't build the dlb host utility).  Includes:
    #   - compiled files (data, rumors, dungeon, *.lev) pre-generated above
    #   - text data (oracles.txt, bogusmon.txt, engrave.txt, ...)
    #   - help files (help, cmdhelp, wizhelp, keyhelp, opthelp, hh)
    #   - other runtime files (license, symbols, tribute, history)
    for dat_file in dat/*; do
        fname=$(basename "${dat_file}")
        # Skip source files (compiled to output files of the same name
        # or different name above) and VCS/metadata files.
        case "${fname}" in
            *.des|*.def|*.base|*.fal|*.tru|\.git*|GENFILES|Makefile*) continue ;;
        esac
        [ -f "${dat_file}" ] && cp "${dat_file}" "${staging_destination}${nethack_hackdir}/" || true
    done

    pkg_staging "${PKG_CODE}" "${VERSION}" "${staging_destination}" "${PACKAGES_DIR}/nethack"
}
