package enact

pipeline: ci: binaries: {
	dest:   "job_local"
	inputs: []
	semantics_version: 24
	fetch: """
		set -euo pipefail
		case "$(uname -m)" in
		  aarch64|arm64) P=linux-aarch64; S_enact="e587d6ec194b0b68e0f711450c41cc9b480a386095b5d8d3e82deb40a643cecd"; S_enve="3b3f4428fc782ebabad8bfd5b3ff4c60de5b4ed910406aeacb9ceb8037179d2f"; S_loader="0831da36e76b6f98a11650b76150ba393749cba61635835be8a9ea7a8510f07b" ;;
		  *) P=linux-x86_64; S_enact="c308f0d2b216cfb289c8a3939e629cead72ed975d1725eec2914d17a95d9a871"; S_enve="f991cfb06d5e9d4e534fa037c0aff50192d2f534c7207692b223fcfe17a7c20d"; S_loader="4b3943f5935b2b7924255143a6dbf9f505af8a2dc2c5ee401b908d578c3ea693" ;;
		esac
		C_enact="b5d657c4805d"
		tag="v0.1.0-dev.83"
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
