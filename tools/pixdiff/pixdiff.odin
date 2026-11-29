package pixdiff

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import stbi "vendor:stb/image"

// Compares every PNG in one folder with the PNG of the same name in another, pixel for pixel.
// Exits 1 if any pixel differs or a file is missing. Use with tools/snapshot.

main :: proc() {
	if len(os.args) != 3 {
		fmt.eprintln("usage: pixdiff <dir_a> <dir_b>")
		os.exit(2)
	}
	a_dir, b_dir := os.args[1], os.args[2]
	files, err := filepath.glob(fmt.tprintf("%s/*.png", a_dir))
	if err != nil || len(files) == 0 {
		fmt.eprintln("no PNGs in", a_dir)
		os.exit(2)
	}
	bad := 0
	for a_path in files {
		name := filepath.base(a_path)
		b_path := fmt.tprintf("%s/%s", b_dir, name)
		aw, ah, bw, bh, ac, bc: i32
		a := stbi.load(strings.clone_to_cstring(a_path), &aw, &ah, &ac, 4)
		b := stbi.load(strings.clone_to_cstring(b_path), &bw, &bh, &bc, 4)
		switch {
		case a == nil || b == nil:
			fmt.printf("%-36s missing or unreadable\n", name)
			bad += 1
		case aw != bw || ah != bh:
			fmt.printf("%-36s sizes differ: %dx%d and %dx%d\n", name, aw, ah, bw, bh)
			bad += 1
		case:
			n := int(aw * ah)
			differ := 0
			for i in 0 ..< n {
				if (^u32)(&a[i * 4])^ != (^u32)(&b[i * 4])^ do differ += 1
			}
			if differ != 0 {
				fmt.printf("%-36s %d of %d pixels differ\n", name, differ, n)
				bad += 1
			}
		}
	}
	if bad != 0 {
		fmt.printf("%d of %d images differ\n", bad, len(files))
		os.exit(1)
	}
	fmt.printf("%d images identical, pixel for pixel\n", len(files))
}
