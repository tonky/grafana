package enact

pipeline: ci: binaries: {
	dest:   "job_local"
	inputs: []
	semantics_version: 18
	fetch: """
		set -euo pipefail
		case "$(uname -m)" in
		  aarch64|arm64) P=linux-aarch64; S_enact="dd764c81cbf5a5b04c8bf8fd73fbcdf186ae9d6e0e1038cd9135587a3748c42c"; S_enve="6cc0c6cca8e4404c35476921079b537ffbeb77ec91c63f0b000e5b9af20fc978"; S_loader="6053338c3e92150bc7c3beb7852b6ec5af588cdd184994283bcf79c3af4f591d" ;;
		  *) P=linux-x86_64; S_enact="97cebb545c15b82c0b961e849b82440c89944c9a5b60ef77f379203b3194b852"; S_enve="1d169f60262b41fd3340562f51cda41bb8a12d2f147389aa36c097f2beeeaed1"; S_loader="23a9d2bfa1088a90f323d87d28569b515b250ac90bfb48c542fdcc924d041160" ;;
		esac
		C_enact="cd42f80b9a98"
		tag="v0.1.0-dev.74"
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
