package enact

pipeline: ci: binaries: {
	dest:   "job_local"
	inputs: []
	semantics_version: 20
	fetch: """
		set -euo pipefail
		case "$(uname -m)" in
		  aarch64|arm64) P=linux-aarch64; S_enact="600e18083bbd54a3b81bd3198972d9387e00c506706b31718195c29c73fea61b"; S_enve="6cc0c6cca8e4404c35476921079b537ffbeb77ec91c63f0b000e5b9af20fc978"; S_loader="b9ecc3381cd1c5a9b3c02e42d84c13807f8201dbdbe92b980a6853851a1300d1" ;;
		  *) P=linux-x86_64; S_enact="9947589962ecfb32261c5aa95150810329d42426369911ad36c72b973163b271"; S_enve="1d169f60262b41fd3340562f51cda41bb8a12d2f147389aa36c097f2beeeaed1"; S_loader="1cbdc63dabb303788b105aa553b5598e86fbd9cd54b38bfadd9413b6674ac9d7" ;;
		esac
		C_enact="f5ca5d8ac0b4"
		tag="v0.1.0-dev.77"
		base="https://github.com/tonky/grafana/releases/download/$tag"
		dest="${ENACT_BINARIES_DIR:?}/$P"
		mkdir -p "$dest"
		bins=(enact enve enact-ebpf-loader)
		verify_bins() { local s="${2:-}"; printf '%s  %s\\n%s  %s\\n%s  %s\\n' "$S_enact" "$1/enact$s" "$S_enve" "$1/enve$s" "$S_loader" "$1/enact-ebpf-loader$s" | sha256sum -c --quiet -; }
		dl() { for b in "${bins[@]}"; do curl -fsSL --retry 6 --retry-all-errors --retry-max-time 90 --connect-timeout 20 --max-time 120 "$base/$b-$P" -o "$1/$b$2" || return 1; done; }
		if [ -n "${ENACT_HOST_CACHE:-}" ] && [ -d "$ENACT_HOST_CACHE" ]; then
		  cdir="$ENACT_HOST_CACHE/shared/enact-bin/$tag/$P"
		  mkdir -p "$cdir"
		  ( flock -x 9
		    trap 'rm -f "$cdir"/*.tmp.$$' EXIT
		    if [ ! -f "$cdir/.complete" ] || ! verify_bins "$cdir"; then
		      rm -f "$cdir/.complete"
		      dl "$cdir" ".tmp.$$"
		      verify_bins "$cdir" ".tmp.$$"
		      for b in "${bins[@]}"; do chmod +x "$cdir/$b.tmp.$$" && mv -f "$cdir/$b.tmp.$$" "$cdir/$b"; done
		      touch "$cdir/.complete"
		    fi
		    cp -p "$cdir/enact" "$cdir/enve" "$cdir/enact-ebpf-loader" "$dest/"
		  ) 9>"$cdir/.lock"
		else
		  dl "$dest" "" && chmod +x "$dest/enact" "$dest/enve" "$dest/enact-ebpf-loader"
		fi
		verify_bins "$dest"
		"""
}
