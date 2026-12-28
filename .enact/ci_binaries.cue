package enact

pipeline: ci: binaries: {
	dest:   "job_local"
	inputs: []
	semantics_version: 23
	fetch: """
		set -euo pipefail
		case "$(uname -m)" in
		  aarch64|arm64) P=linux-aarch64; S_enact="3f81b427afe2e5f7d9532174f84afe38866b6795f8803e2f3a9f8b18d93a70a4"; S_enve="6cc0c6cca8e4404c35476921079b537ffbeb77ec91c63f0b000e5b9af20fc978"; S_loader="14bacc6309fda0e5945953f3120536fd0b3ba7aa75ae02fb47206424f38d6c8c" ;;
		  *) P=linux-x86_64; S_enact="2e6e7eff3fd1b11e8871c3e26f70128d33c82a41cf20be9b925289e8008e7b56"; S_enve="1d169f60262b41fd3340562f51cda41bb8a12d2f147389aa36c097f2beeeaed1"; S_loader="9dc8942ad52a512fec24dd7c0556c1de207733b9cd03af7c74d0f299754934c4" ;;
		esac
		C_enact="50578bcc231e"
		tag="v0.1.0-dev.82"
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
