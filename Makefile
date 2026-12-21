.PHONY: all clean

# All builds go through build.sh (needs zig, git and curl), see the README
all:
	./build.sh

clean:
	rm -rf build dist
