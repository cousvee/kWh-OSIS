import type { Metadata } from "next";
import { Geist_Mono, Inter } from "next/font/google";
import "./globals.css";
import { cn } from "@/lib/utils";

const inter = Inter({ subsets: ["latin"], variable: "--font-sans" });

// Only used for queue numbers and voucher codes.
const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

export const metadata: Metadata = {
  title: "KWh Antrian",
  description: "Pesan makanan dan minuman, dapatkan nomor antrian.",
};

// Shown only on browsers too old for this site's styling (no CSS @layer support).
// Plain inline styles and an ES5 script, so it works even where the rest of the page does not.
const OLD_BROWSER_CHECK =
  "if(typeof CSSLayerBlockRule==='undefined'){var e=document.getElementById('kwh-old-browser');if(e)e.style.display='block'}";

export default function RootLayout({ children }: LayoutProps<"/">) {
  return (
    <html lang="id" className={cn("h-full", "antialiased", geistMono.variable, "font-sans", inter.variable)}>
      <body className="min-h-full flex flex-col">
        <div
          id="kwh-old-browser"
          role="alert"
          suppressHydrationWarning
          style={{ display: "none", padding: 16, background: "#fff3cd", color: "#000", fontFamily: "sans-serif", fontSize: 16, lineHeight: 1.4 }}
        >
          <b>Browser di HP ini terlalu lama untuk halaman ini.</b> Perbarui Chrome atau Safari lewat Play Store atau App Store, atau buka halaman ini dengan HP lain. Jika masih gagal, pesan langsung ke panitia di stan.
        </div>
        <script dangerouslySetInnerHTML={{ __html: OLD_BROWSER_CHECK }} />
        {children}
      </body>
    </html>
  );
}
