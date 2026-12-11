package enact

pipeline: ci: binaries: {
	dest:   "job_local"
	inputs: []
	fetch: """
		set -euo pipefail
		case "$(uname -m)" in
		  aarch64|arm64) P=linux-aarch64; S_enact="57df793be6ef1f5f9b385bdb5fd932cd40bb5d6046d1919b138eb0f44d291fe6"; S_enve="9dbb6bac081c80b786738bc586142969dfbca34e7d073487386f75ff862dcf1e"; S_loader="f09b59dc8d8f41fa02be309a0a1395825c897ab1157e2b786dbd6db3931580c3" ;;
		  *) P=linux-x86_64; S_enact="0014c78c0f7a5c901c44c1a3474137e5f1115ab2cc09660f91ff4316da36b878"; S_enve="485f6451b6ebdeed4fc5fb977aba43df036553cb8581bdac00072f9493a2bfb4"; S_loader="95ea7e7ecafe2ec9a583812a670ad31684a14464168299bd8d06bc2dfd4827f6" ;;
		esac
		tag="enact-bin-7259f2d7cdbe4cb0-cb-e21ae1a1dc65"
		base="https://github.com/tonky/grafana/releases/download/$tag"
		dest="${ENACT_BINARIES_DIR:?}/$P"
		mkdir -p "$dest"
		bins=(enact enve enact-ebpf-loader)
		verify_bins() { local s="${2:-}"; printf '%s  %s\\n%s  %s\\n%s  %s\\n' "$S_enact" "$1/enact$s" "$S_enve" "$1/enve$s" "$S_loader" "$1/enact-ebpf-loader$s" | sha256sum -c --quiet -; }
		dl() { for b in "${bins[@]}"; do curl -fsSL --retry 4 --retry-all-errors --retry-delay 2 --connect-timeout 20 --max-time 120 "$base/$b-$P" -o "$1/$b$2"; done; }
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
