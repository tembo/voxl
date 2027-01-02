with import <nixpkgs> {}; buildEnv { name="qemu"; paths=[ qemu_kvm xorriso socat ]; pathsToLink=["/bin" "/share"]; }
