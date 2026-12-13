#include "MTPBridge.h"
#include <errno.h>
#include <libmtp.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct GalaxyMTPSession {
    LIBMTP_mtpdevice_t *device;
};

GalaxyMTPResult galaxy_mtp_open(uint16_t vendor_id, uint16_t product_id, GalaxyMTPSession **session) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, LIBMTP_Init);
    *session = NULL;

    LIBMTP_raw_device_t *devices = NULL;
    int count = 0;
    LIBMTP_error_number_t result = LIBMTP_Detect_Raw_Devices(&devices, &count);
    if (result != LIBMTP_ERROR_NONE) {
        free(devices);
        return result == LIBMTP_ERROR_NO_DEVICE_ATTACHED ? GALAXY_MTP_UNAVAILABLE : GALAXY_MTP_OPEN_FAILED;
    }

    LIBMTP_raw_device_t *match = NULL;
    for (int i = 0; i < count; ++i) {
        LIBMTP_device_entry_t entry = devices[i].device_entry;
        if (entry.vendor_id != vendor_id || entry.product_id != product_id)
            continue;
        if (match) {
            free(devices);
            return GALAXY_MTP_AMBIGUOUS;
        }
        match = &devices[i];
    }
    if (!match) {
        free(devices);
        return GALAXY_MTP_UNAVAILABLE;
    }

    LIBMTP_mtpdevice_t *device = LIBMTP_Open_Raw_Device_Uncached(match);
    free(devices);
    if (!device)
        return GALAXY_MTP_OPEN_FAILED;

    *session = malloc(sizeof(**session));
    if (!*session) {
        LIBMTP_Release_Device(device);
        return GALAXY_MTP_OPEN_FAILED;
    }
    (*session)->device = device;
    return GALAXY_MTP_OK;
}

void galaxy_mtp_close(GalaxyMTPSession *session) {
    if (session) {
        LIBMTP_Release_Device(session->device);
        free(session);
    }
}

GalaxyMTPResult galaxy_mtp_storages(GalaxyMTPSession *session, GalaxyMTPStorageVisitor visit, void *context) {
    LIBMTP_mtpdevice_t *device = session->device;
    LIBMTP_Clear_Errorstack(device);
    if (LIBMTP_Get_Storage(device, LIBMTP_STORAGE_SORTBY_NOTSORTED) < 0 || !device->storage)
        return GALAXY_MTP_STORAGE_UNAVAILABLE;

    for (LIBMTP_devicestorage_t *storage = device->storage; storage; storage = storage->next)
        visit(storage->id, storage->StorageDescription, context);
    return GALAXY_MTP_OK;
}

GalaxyMTPResult galaxy_mtp_list(GalaxyMTPSession *session, uint32_t storage_id, uint32_t parent_id,
                               GalaxyMTPFileVisitor visit, void *context) {
    LIBMTP_mtpdevice_t *device = session->device;
    LIBMTP_Clear_Errorstack(device);
    uint32_t *children = NULL;
    int count = LIBMTP_Get_Children(device, storage_id, parent_id, &children);
    if (count < 0)
        return GALAXY_MTP_READ_FAILED;

    GalaxyMTPResult result = GALAXY_MTP_OK;
    for (int i = 0; i < count; ++i) {
        LIBMTP_file_t *file = LIBMTP_Get_Filemetadata(device, children[i]);
        if (!file) {
            result = GALAXY_MTP_READ_FAILED;
            break;
        }
        visit(file->item_id, file->filename, file->filetype == LIBMTP_FILETYPE_FOLDER, file->filesize, context);
        LIBMTP_destroy_file_t(file);
    }
    free(children);
    return result;
}

struct DownloadTarget {
    int fd;
    GalaxyMTPProgress progress;
    const void *context;
    bool discard;
};

static int download_progress(uint64_t completed, uint64_t total, const void *context) {
    struct DownloadTarget *target = (struct DownloadTarget *)context;
    if (!target->discard && target->progress && target->progress(completed, total, target->context))
        target->discard = true;
    // Finish the read transaction so cancellation leaves the Galaxy session usable.
    return 0;
}

static uint16_t write_download(void *params, void *context, uint32_t length,
                               unsigned char *bytes, uint32_t *written) {
    (void)params;
    struct DownloadTarget *target = context;
    if (target->discard) {
        *written = length;
        return LIBMTP_HANDLER_RETURN_OK;
    }

    *written = 0;
    while (*written < length) {
        ssize_t count = write(target->fd, bytes + *written, length - *written);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return LIBMTP_HANDLER_RETURN_ERROR;
        *written += (uint32_t)count;
    }
    return LIBMTP_HANDLER_RETURN_OK;
}

GalaxyMTPResult galaxy_mtp_download(GalaxyMTPSession *session, uint32_t object_id, int fd,
                                   GalaxyMTPProgress progress, const void *context) {
    LIBMTP_mtpdevice_t *device = session->device;
    struct DownloadTarget target = {.fd = fd, .progress = progress, .context = context};
    LIBMTP_Clear_Errorstack(device);
    if (LIBMTP_Get_File_To_Handler(device, object_id, write_download, &target, download_progress, &target) == 0)
        return target.discard ? GALAXY_MTP_CANCELLED : GALAXY_MTP_OK;

    for (LIBMTP_error_t *error = LIBMTP_Get_Errorstack(device); error; error = error->next) {
        if (error->errornumber == LIBMTP_ERROR_CANCELLED)
            return GALAXY_MTP_CANCELLED;
    }
    return GALAXY_MTP_READ_FAILED;
}

GalaxyMTPResult galaxy_mtp_stage_upload(GalaxyMTPSession *session, uint32_t storage_id, uint32_t parent_id,
                                       const char *name, uint64_t size, int fd, uint32_t *object_id,
                                       GalaxyMTPProgress progress, const void *context) {
    *object_id = 0;
    LIBMTP_file_t *file = LIBMTP_new_file_t();
    if (!file)
        return GALAXY_MTP_WRITE_FAILED;
    file->filename = strdup(name);
    if (!file->filename) {
        LIBMTP_destroy_file_t(file);
        return GALAXY_MTP_WRITE_FAILED;
    }
    file->storage_id = storage_id;
    file->parent_id = parent_id;
    file->filetype = LIBMTP_FILETYPE_UNKNOWN;
    file->filesize = size;

    LIBMTP_mtpdevice_t *device = session->device;
    LIBMTP_Clear_Errorstack(device);
    int result = LIBMTP_Send_File_From_File_Descriptor(device, fd, file, progress, context);
    *object_id = file->item_id;
    LIBMTP_destroy_file_t(file);
    return result == 0 ? GALAXY_MTP_OK : GALAXY_MTP_WRITE_FAILED;
}

static bool upload_matches(const LIBMTP_file_t *file, uint32_t storage_id, uint32_t parent_id,
                           const char *name) {
    return file && file->storage_id == storage_id &&
           (file->parent_id == parent_id || (parent_id == UINT32_MAX && file->parent_id == 0)) &&
           file->filetype != LIBMTP_FILETYPE_FOLDER && file->filename && strcmp(file->filename, name) == 0;
}

GalaxyMTPResult galaxy_mtp_finish_upload(GalaxyMTPSession *session, uint32_t storage_id, uint32_t parent_id,
                                        uint32_t object_id, uint64_t size,
                                        const char *temporary_name, const char *final_name) {
    if (object_id == 0 || object_id == UINT32_MAX)
        return GALAXY_MTP_WRITE_FAILED;

    LIBMTP_mtpdevice_t *device = session->device;
    LIBMTP_Clear_Errorstack(device);
    LIBMTP_file_t *file = LIBMTP_Get_Filemetadata(device, object_id);
    if (!upload_matches(file, storage_id, parent_id, temporary_name) || (final_name && file->filesize != size)) {
        if (file) LIBMTP_destroy_file_t(file);
        return GALAXY_MTP_WRITE_FAILED;
    }

    if (!final_name) {
        LIBMTP_destroy_file_t(file);
        return LIBMTP_Delete_Object(device, object_id) == 0 ? GALAXY_MTP_OK : GALAXY_MTP_WRITE_FAILED;
    }

    int result = LIBMTP_Set_File_Name(device, file, final_name);
    LIBMTP_destroy_file_t(file);
    if (result != 0)
        return GALAXY_MTP_UPLOAD_UNVERIFIED;

    file = LIBMTP_Get_Filemetadata(device, object_id);
    bool confirmed = upload_matches(file, storage_id, parent_id, final_name) && file->filesize == size;
    if (file) LIBMTP_destroy_file_t(file);
    return confirmed ? GALAXY_MTP_OK : GALAXY_MTP_UPLOAD_UNVERIFIED;
}
