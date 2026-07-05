termtris: termtris.asm
	nasm -f elf64 termtris.asm -o termtris.o
	ld -o termtris termtris.o

clean:
	rm -f termtris termtris.o
