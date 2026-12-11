/**
 * Server functions raise short error codes (e.g. "NO_ACTIVE_EVENT").
 * Raw database errors are never shown to customers: everything is mapped
 * to a human-readable Indonesian message here.
 */
export class KwhError extends Error {
  code: string;
  detail?: string;
  constructor(code: string, detail?: string) {
    super(code);
    this.name = "KwhError";
    this.code = code;
    this.detail = detail;
  }
}

const MESSAGES: Record<string, string> = {
  NO_ACTIVE_EVENT: "Belum ada acara yang sedang berlangsung. Silakan hubungi panitia.",
  ORDERS_PAUSED: "Pemesanan sedang ditutup sementara. Silakan coba lagi sebentar lagi.",
  RATE_LIMITED: "Terlalu banyak pesanan dari jaringan ini. Tunggu sebentar lalu coba lagi.",
  TOO_MANY_OPEN_ORDERS: "Anda masih punya banyak pesanan yang belum selesai. Selesaikan dulu pesanan sebelumnya.",
  EVENT_CLOSED: "Acara sudah ditutup. Pesanan tidak bisa dibuat lagi.",
  EMPTY_CART: "Keranjang masih kosong. Pilih menu terlebih dahulu.",
  INVALID_CUSTOMER_NAME: "Nama wajib diisi (maksimal 60 karakter).",
  INVALID_CUSTOMER_CLASS: "Kelas wajib diisi (maksimal 20 karakter).",
  INVALID_QUANTITY: "Jumlah tidak valid. Pilih 1 sampai 50 untuk setiap menu.",
  INVALID_ITEMS: "Ada menu yang tidak valid. Muat ulang halaman lalu coba lagi.",
  PRODUCT_NOT_FOUND: "Ada menu yang sudah tidak ada. Menu sudah diperbarui, silakan periksa pesanan Anda.",
  INVALID_NOTE: "Catatan terlalu panjang (maksimal 200 karakter).",
  CATEGORY_CLOSED: "Kategori ini sedang tidak dilayani. Menu sudah diperbarui, silakan periksa pesanan Anda.",
  VARIANT_REQUIRED: "Pilih varian untuk menu ini terlebih dahulu.",
  INVALID_VARIANT: "Nama varian wajib diisi (maksimal 40 karakter).",
  DUPLICATE_VARIANT: "Varian dengan nama itu sudah ada pada menu ini.",
  TOO_MANY_VARIANTS: "Satu menu maksimal punya 30 varian.",
  VARIANT_NOT_FOUND: "Varian tidak ditemukan. Muat ulang halaman.",
  INVALID_CATEGORIES: "Minimal satu kategori harus tampil.",
  INVALID_REQUEST: "Permintaan tidak valid. Muat ulang halaman lalu coba lagi.",
  INVALID_CREDENTIALS: "Peran atau passcode salah.",
  TOO_MANY_ATTEMPTS: "Terlalu banyak percobaan gagal. Tunggu beberapa menit lalu coba lagi.",
  SESSION_INVALID: "Sesi tidak valid. Silakan masuk kembali.",
  SESSION_EXPIRED: "Sesi sudah berakhir. Silakan masuk kembali.",
  FORBIDDEN: "Anda tidak punya izin untuk tindakan ini.",
  PASSCODE_CHANGE_REQUIRED: "Anda harus mengganti passcode sementara terlebih dahulu.",
  PASSCODE_INVALID: "Passcode baru harus 6 sampai 72 karakter.",
  INVALID_CURRENT_PASSCODE: "Passcode saat ini salah.",
  PASSCODE_SAME: "Passcode baru tidak boleh sama dengan yang lama.",
  ORDER_NOT_FOUND: "Pesanan tidak ditemukan.",
  ORDER_CANCELLED: "Pesanan ini sudah dibatalkan.",
  INVALID_TRANSITION: "Status pesanan sudah berubah. Daftar diperbarui.",
  INVALID_STATUS: "Status tidak valid.",
  REASON_REQUIRED: "Alasan pembatalan wajib diisi (minimal 3 karakter).",
  ORDER_PAID_REVERSE_FIRST: "Pesanan sudah dibayar. Admin harus membatalkan pembayaran dulu.",
  ORDERS_STILL_ACTIVE: "Masih ada pesanan yang belum selesai.",
  EVENT_ALREADY_ACTIVE: "Masih ada acara yang aktif. Tutup acara itu dulu.",
  INVALID_EVENT_NAME: "Nama acara wajib diisi (maksimal 100 karakter).",
  EVENT_NOT_FOUND: "Acara tidak ditemukan.",
  EVENT_NOT_ARCHIVABLE: "Hanya acara yang sudah ditutup yang bisa diarsipkan.",
  EVENT_ARCHIVED: "Acara ini sudah diarsipkan dan tidak bisa diubah.",
  INVALID_PRODUCT: "Data menu tidak valid. Periksa nama, harga (0 sampai 10.000.000) dan kategori.",
  PRODUCT_NOT_FOUND_ADMIN: "Menu tidak ditemukan.",
  INVALID_EXPENSE: "Data modal tidak valid. Periksa pekerja, barang, kategori, jumlah dan tanggal.",
  EXPENSE_NOT_FOUND: "Data modal tidak ditemukan.",
  EXPENSE_VOIDED: "Data modal ini sudah dibatalkan dan tidak bisa diubah.",
  NOTE_REQUIRED: "Catatan wajib diisi (minimal 3 karakter).",
  ORDER_NOT_PAID: "Pesanan ini belum dibayar.",
  IMMUTABLE_RECORD: "Data ini tidak boleh diubah.",
  VOUCHER_INVALID: "Kode voucher tidak valid atau sudah dipakai.",
  VOUCHER_EXPIRED: "Voucher sudah kedaluwarsa.",
  VOUCHER_INACTIVE: "Voucher nonaktif.",
  VOUCHER_NO_DISCOUNT: "Voucher ini tidak memberi potongan untuk pesanan ini.",
  VOUCHER_TOO_MANY_ATTEMPTS: "Terlalu banyak kode salah. Tunggu beberapa menit lalu coba lagi.",
  VOUCHER_ORDER_PAID: "Pesanan sudah dibayar. Voucher tidak bisa dipasang atau dilepas.",
  ORDER_HAS_VOUCHER: "Pesanan ini sudah memakai voucher. Lepas dulu jika ingin mengganti.",
  VOUCHER_NOT_FOUND: "Voucher tidak ditemukan.",
  INVALID_VOUCHER_PARAMS: "Data voucher tidak valid. Periksa jumlah (1-1000), nilai, batas maksimal, minimal belanja, maksimal pemakaian dan tanggal.",
  VOUCHER_GENERATION_FAILED: "Gagal membuat kode unik. Coba lagi.",
  NETWORK:
    "Koneksi bermasalah. Periksa internet Anda lalu tekan BUAT PESANAN lagi. Pesanan tidak akan terkirim dua kali.",
  CONFIG: "Aplikasi belum dikonfigurasi dengan benar. Silakan hubungi panitia.",
  UNKNOWN: "Terjadi kesalahan di server. Silakan coba lagi sebentar lagi.",
};

export function messageFor(err: unknown): string {
  const e = err instanceof KwhError ? err : new KwhError("UNKNOWN");
  if (e.code === "PRODUCT_UNAVAILABLE") {
    return e.detail
      ? `Maaf, ${e.detail} baru saja habis. Menu sudah diperbarui.`
      : "Maaf, ada menu yang baru saja habis. Menu sudah diperbarui.";
  }
  if (e.code === "VOUCHER_MIN_SPEND") {
    const n = Number(e.detail);
    return Number.isFinite(n) ? `Minimal belanja Rp${n.toString().replace(/\B(?=(\d{3})+(?!\d))/g, ".")} untuk voucher ini.` : "Belanja belum mencapai minimal untuk voucher ini.";
  }
  return MESSAGES[e.code] ?? MESSAGES.UNKNOWN;
}
