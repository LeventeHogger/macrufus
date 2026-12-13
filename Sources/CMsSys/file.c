/******************************************************************
    Copyright (C) 2009  Henrik Carlqvist
    Modified for Rufus/Windows (C) 2011-2019  Pete Batard
    Modified for MacRufus/macOS: POSIX file descriptors replace the Windows HANDLE I/O.

    This program is free software; you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation; either version 2 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.
******************************************************************/
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <inttypes.h>
#include <errno.h>
#include <unistd.h>

#include "file.h"
#include "CMsSys.h"

extern unsigned long ulBytesPerSector;

/* Rufus' WRITE_RETRIES and WRITE_TIMEOUT (rufus.h) */
#define WRITE_RETRIES 4
#define WRITE_TIMEOUT 5000

void (*ms_sys_log)(const char *msg) = NULL;
int (*ms_sys_cancelled)(void) = NULL;

static int cancelled(void) { return ms_sys_cancelled != NULL && ms_sys_cancelled(); }

static void uprintf(const char *format, ...)
{
   char buf[512];
   va_list ap;
   va_start(ap, format);
   vsnprintf(buf, sizeof(buf), format, ap);
   va_end(ap);
   /* ms-sys messages end with '\n'; uprintf() adds its own line break */
   size_t n = strlen(buf);
   while (n > 0 && buf[n - 1] == '\n')
      buf[--n] = 0;
   if (ms_sys_log != NULL)
      ms_sys_log(buf);
   else
      fprintf(stderr, "%s\n", buf);
}

static int fd_of(void *hDrive) { return (int)(intptr_t)hDrive; }

/* MacRufus: Rufus' WriteFileWithRetry() (stdio.c) on a file descriptor: the whole buffer per try, its log lines,
   WRITE_TIMEOUT between tries, no retry when the disk is full and no (further) try once the user cancelled.
   Returns 0 with errno set on failure (ECANCELED when cancelled before the first try). The Swift callers have the
   same in RufusCore/WriteRetry.swift. */
static int write_with_retry(int fd, const void *pBuf, size_t Size, off_t Offset)
{
   int nTry, err = ECANCELED;

   for (nTry = 1; nTry <= WRITE_RETRIES && !cancelled(); nTry++) {
      ssize_t n = pwrite(fd, pBuf, Size, Offset);
      if (n >= 0) {
         if ((size_t)n == Size)
            return 1;
         uprintf("Wrote %d bytes but requested %d", (int)n, (int)Size);
         err = EIO;
      } else {
         err = errno;
         uprintf("Write error %s", strerror(err));
         if (err == ENOSPC || cancelled())
            break;
      }
      if (nTry < WRITE_RETRIES) {
         uprintf("Retrying in %d seconds...", WRITE_TIMEOUT / 1000);
         sleep(WRITE_TIMEOUT / 1000);
      }
   }
   errno = err;
   return 0;
}

/* Returns the number of bytes written or -1 on error */
int64_t write_sectors(void *hDrive, uint64_t SectorSize,
                      uint64_t StartSector, uint64_t nSectors,
                      const void *pBuf)
{
   uint64_t Size;

   if((nSectors*SectorSize) > 0xFFFFFFFFUL)
   {
      uprintf("write_sectors: nSectors x SectorSize is too big\n");
      return -1;
   }
   Size = nSectors*SectorSize;

   if(!write_with_retry(fd_of(hDrive), pBuf, (size_t)Size, (off_t)(StartSector*SectorSize)))
   {
      uprintf("write_sectors: Write error %s\n", strerror(errno));
      uprintf("  StartSector: 0x%08" PRIx64 ", nSectors: 0x%" PRIx64 ", SectorSize: 0x%" PRIx64 "\n", StartSector, nSectors, SectorSize);
      return -1;
   }
   return (int64_t)Size;
}

/* Returns the number of bytes read or -1 on error */
int64_t read_sectors(void *hDrive, uint64_t SectorSize,
                     uint64_t StartSector, uint64_t nSectors,
                     void *pBuf)
{
   uint64_t Size, done = 0;

   if((nSectors*SectorSize) > 0xFFFFFFFFUL)
   {
      uprintf("read_sectors: nSectors x SectorSize is too big\n");
      return -1;
   }
   Size = nSectors*SectorSize;

   while (done < Size) {
      ssize_t n = pread(fd_of(hDrive), (uint8_t*)pBuf + done, (size_t)(Size - done),
                        (off_t)(StartSector*SectorSize + done));
      if (n <= 0) {
         uprintf("read_sectors: Read error %s\n", (n < 0) ? strerror(errno) : "");
         uprintf("  Read: %d, Expected: %" PRIu64 "\n", (int)done, nSectors*SectorSize);
         uprintf("  StartSector: 0x%08" PRIx64 ", nSectors: 0x%" PRIx64 ", SectorSize: 0x%" PRIx64 "\n", StartSector, nSectors, SectorSize);
         break;
      }
      done += (uint64_t)n;
   }
   return (int64_t)done;
}

/*
* The following calls use a hijacked fp that contains:
* fp->_handle: a file descriptor (intptr_t)
* fp->_offset: a file offset
*/

int contains_data(FILE *fp, uint64_t Position,
	const void *pData, uint64_t Len)
{
   int r = 0;
   unsigned char *aucBuf = aligned_alloc(16, MAX_DATA_LEN);

   if(aucBuf == NULL)
      return 0;

   if(!read_data(fp, Position, aucBuf, Len))
      goto out;

   if(memcmp(pData, aucBuf, (size_t)Len))
      goto out;

   r = 1;

out:
   free(aucBuf);
   return r;
} /* contains_data */

int read_data(FILE *fp, uint64_t Position,
              void *pData, uint64_t Len)
{
   int r = 0;
   unsigned char *aucBuf = aligned_alloc(16, MAX_DATA_LEN);
   FAKE_FD* fd = (FAKE_FD*)fp;
   void *hDrive = fd->_handle;
   uint64_t StartSector, EndSector, NumSectors;

   if (aucBuf == NULL)
      return 0;

   Position += fd->_offset;

   StartSector = Position/ulBytesPerSector;
   EndSector   = (Position+Len+ulBytesPerSector -1)/ulBytesPerSector;
   NumSectors  = (size_t)(EndSector - StartSector);

   if((NumSectors*ulBytesPerSector) > MAX_DATA_LEN)
   {
      uprintf("read_data: Please increase MAX_DATA_LEN in file.h\n");
      goto out;
   }

   if(Len > 0xFFFFFFFFUL)
   {
      uprintf("read_data: Len is too big\n");
      goto out;
   }

   if(read_sectors(hDrive, ulBytesPerSector, StartSector,
                     NumSectors, aucBuf) <= 0)
   goto out;

   memcpy(pData, &aucBuf[Position - StartSector*ulBytesPerSector], (size_t)Len);

   r = 1;

out:
   free(aucBuf);
   return r;
}  /* read_data */

/* May read/write the same sector many times, but compatible with existing ms-sys */
int write_data(FILE *fp, uint64_t Position,
               const void *pData, uint64_t Len)
{
   int r = 0;
   unsigned char *aucBuf = aligned_alloc(4096, MAX_DATA_LEN);
   FAKE_FD* fd = (FAKE_FD*)fp;
   void *hDrive = fd->_handle;
   uint64_t StartSector, EndSector, NumSectors;

   if (aucBuf == NULL)
      return 0;

   Position += fd->_offset;

   StartSector = Position/ulBytesPerSector;
   EndSector   = (Position+Len+ulBytesPerSector-1)/ulBytesPerSector;
   NumSectors  = EndSector - StartSector;

   if((NumSectors*ulBytesPerSector) > MAX_DATA_LEN)
   {
      uprintf("write_data: Please increase MAX_DATA_LEN in file.h\n");
      goto out;
   }

   if(Len > 0xFFFFFFFFUL)
   {
      uprintf("write_data: Len is too big\n");
      goto out;
   }

   /* Data to write may not be aligned on a sector boundary => read into a sector buffer first */
   if(read_sectors(hDrive, ulBytesPerSector, StartSector,
                     NumSectors, aucBuf) <= 0)
      goto out;

   if(!memcpy(&aucBuf[Position - StartSector*ulBytesPerSector], pData, (size_t)Len))
      goto out;

   if(write_sectors(hDrive, ulBytesPerSector, StartSector,
                     NumSectors, aucBuf) <= 0)
      goto out;

   r = 1;

out:
   free(aucBuf);
   return r;
} /* write_data */
