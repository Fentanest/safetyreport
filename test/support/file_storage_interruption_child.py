import os
import sys
import time
with open(sys.argv[1] + ".file-storage-part", "wb") as output:
    output.write(b'{"unfinished":')
    output.flush()
    os.fsync(output.fileno())
print("stage-written", flush=True)
while True:
    time.sleep(60)
