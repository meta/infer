/*
 * Copyright (c) Facebook, Inc. and its affiliates.
 *
 * This source code is licensed under the MIT license found in the
 * LICENSE file in the root directory of this source tree.
 */

package codetoanalyze.java.infer;

import android.app.Activity;
import android.content.Context;
import android.content.res.Resources;
import android.content.res.TypedArray;
import com.fasterxml.jackson.core.JsonFactory;
import com.fasterxml.jackson.core.JsonParser;
import com.fasterxml.jackson.core.json.UTF8StreamJsonParser;
import com.google.common.base.Preconditions;
import com.google.common.io.Closeables;
import java.io.BufferedInputStream;
import java.io.Closeable;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileNotFoundException;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.ObjectInputStream;
import java.io.ObjectOutputStream;
import java.io.OutputStream;
import java.io.PipedInputStream;
import java.io.PipedOutputStream;
import java.io.PrintStream;
import java.io.PrintWriter;
import java.io.RandomAccessFile;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.HttpURLConnection;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketException;
import java.net.StandardSocketOptions;
import java.net.URI;
import java.net.URL;
import java.net.URLClassLoader;
import java.net.URLConnection;
import java.nio.ByteBuffer;
import java.nio.channels.AsynchronousFileChannel;
import java.nio.channels.AsynchronousServerSocketChannel;
import java.nio.channels.AsynchronousSocketChannel;
import java.nio.channels.DatagramChannel;
import java.nio.channels.FileChannel;
import java.nio.channels.Pipe;
import java.nio.channels.Selector;
import java.nio.channels.ServerSocketChannel;
import java.nio.channels.SocketChannel;
import java.nio.file.FileSystem;
import java.nio.file.FileSystems;
import java.nio.file.Path;
import java.nio.file.WatchService;
import java.util.ArrayList;
import java.util.Enumeration;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Scanner;
import java.util.concurrent.TimeUnit;
import java.util.jar.JarFile;
import java.util.jar.JarInputStream;
import java.util.jar.JarOutputStream;
import java.util.zip.DataFormatException;
import java.util.zip.Deflater;
import java.util.zip.DeflaterOutputStream;
import java.util.zip.GZIPInputStream;
import java.util.zip.GZIPOutputStream;
import java.util.zip.Inflater;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import javax.net.ssl.HttpsURLConnection;

public class ResourceLeaks {

  // FileOutputStream tests

  public void fileOutputStreamNotClosedBad() throws IOException {
    FileOutputStream fis = new FileOutputStream("file.txt");
  }

  public void fileOutputStreamNotClosedAfterWriteNoTryBad() throws IOException {
    byte[] arr = {1, 2, 3};
    FileOutputStream fis = new FileOutputStream("file.txt");
    fis.write(arr);
    fis.close();
  }

  public void fileOutputStreamNotClosedAfterWriteBad() {
    byte[] arr = {1, 2, 3};
    FileOutputStream fis = null;
    try {
      fis = new FileOutputStream("file.txt");
      fis.write(arr);
      fis.close();
    } catch (IOException e) {
    }
  }

  public void fileOutputStreamClosedAfterWriteAlmostOk() throws IOException {
    byte[] arr = {1, 2, 3};
    FileOutputStream fis = null;
    try {
      fis = new FileOutputStream("file.txt");
      fis.write(arr);
      fis.close();
    } catch (IOException e) {
      if (fis != null) fis.close();
      // there is stil a possible leakage if close() raises an exception but we
      // ignore this case and mark this method as Ok.
    }
  }

  public void fileOutputStreamClosedAfterWriteOk() throws IOException {
    byte[] arr = {1, 2, 3};
    FileOutputStream fis = null;
    try {
      fis = new FileOutputStream("file.txt");
      fis.write(arr);
    } finally {
      if (fis != null) fis.close();
    }
  }

  public void fileOutputStreamClosedOk() throws IOException {
    FileOutputStream fis = new FileOutputStream("file.txt");
    fis.close();
  }

  public void fileOutputStreamOneLeakBad() throws IOException {
    FileOutputStream fis = new FileOutputStream("file.txt");
    if (fis != null) {
    } else {
    }
  }

  public int fileOutputStreamTwoLeaksBad1(boolean ok) throws IOException {
    FileOutputStream fis = new FileOutputStream("file.txt");
    if (ok) {
      fis.write(1);
      return 1;
    } else {
      fis.write(2);
      return 2;
    }
  }

  public void fileOutputStreamTwoLeaksBad2() throws IOException {
    FileOutputStream fis = new FileOutputStream("file.txt");
    if (fis != null) {
    } else {
    }
    fis = new FileOutputStream("x");
  }

  // TwoResources tests

  public static void twoResourcesBad() throws IOException {
    FileInputStream fis = null;
    FileOutputStream fos = null;
    try {
      fis = new FileInputStream(new File("infile.txt"));
      fos = new FileOutputStream(new File("outfile.txt"));
      fos.write(fis.read());
    } finally {
      if (fis != null) fis.close();
      if (fos != null) fos.close();
    }
  }

  public static void twoResourcesHeliosFixOk() throws IOException {
    FileInputStream fis = null;
    FileOutputStream fos = null;
    try {
      fis = new FileInputStream(new File("whatever.txt"));
      try {
        fos = new FileOutputStream(new File("everwhat.txt"));
        fos.write(fis.read());
      } finally {
        if (fos != null) fos.close();
      }
    } finally {
      if (fis != null) fis.close();
    }
  }

  public static void twoResourcesCommonFixOk() throws IOException {
    FileInputStream fis = null;
    FileOutputStream fos = null;
    try {
      fis = new FileInputStream(new File("infile.txt"));
      fos = new FileOutputStream(new File("outfile.txt"));
      fos.write(fis.read());
    } finally {
      try {
        if (fis != null) fis.close();
      } catch (Exception e) {
      }
      try {
        if (fos != null) fos.close();
      } catch (Exception e) {
      }
    }
  }

  public static void twoResourcesServerSocketBad() throws IOException {
    ServerSocket a = null;
    ServerSocket b = null;
    try {
      a = new ServerSocket();
      b = new ServerSocket();
    } finally {
      if (a != null) a.close();
      if (b != null) b.close();
    }
  }

  public static void twoResourcesRandomAccessFileBad() throws IOException {
    RandomAccessFile a = null;
    RandomAccessFile b = null;
    try {
      a = new RandomAccessFile("", "rw");
      b = new RandomAccessFile("", "rw");
    } finally {
      if (a != null) a.close();
      if (b != null) b.close();
    }
  }

  public static void twoResourcesRandomAccessFileCommonFixOk() throws IOException {
    RandomAccessFile a = null;
    RandomAccessFile b = null;
    try {
      a = new RandomAccessFile("", "rw");
      b = new RandomAccessFile("", "rw");
    } finally {
      try {
        if (a != null) a.close();
      } catch (Exception e) {
      }
      try {
        if (b != null) b.close();
      } catch (Exception e) {
      }
    }
  }

  // Repro for facebook/infer#2104: RandomAccessFile constructors were not modeled as
  // allocating resources, so bare leaks were false negatives.
  public static void randomAccessFileNotClosedBad() throws IOException {
    new RandomAccessFile("file.txt", "r");
  }

  public static void randomAccessFileClosedOk() throws IOException {
    RandomAccessFile f = null;
    try {
      f = new RandomAccessFile("file.txt", "r");
    } finally {
      if (f != null) f.close();
    }
  }

  // NestedResource tests

  // BufferedInputStream does not throw exception, and its close
  // closes the FileInputStream as well
  public void nestedOk() throws IOException {
    BufferedInputStream b = new BufferedInputStream(new FileInputStream("file.txt"));
    b.close();
  }

  // GZipInputStream can throw IO Exception
  // in which case the new FileInputStream will be dangling
  public void nestedBad1() throws IOException {
    GZIPInputStream g = new GZIPInputStream(new FileInputStream("file.txt"));
    g.close();
  }

  public void nestedBad2() throws IOException {
    GZIPOutputStream g = new GZIPOutputStream(new FileOutputStream("file.txt"));
    g.close();
  }

  /* Fixed versions of this are below with ObjectInputStream tests */
  public void objectInputStreamClosedNestedBad() throws IOException {
    ObjectInputStream oin = null;
    try {
      oin = new ObjectInputStream(new FileInputStream("file.txt"));
      int a = oin.available();
    } catch (IOException e) {
    } finally {
      if (oin != null) oin.close();
    }
  }

  /* Fixed versions of this are below with ObjectInputStream tests */
  public void objectOutputStreamClosedNestedBad() throws IOException {
    ObjectOutputStream oin = null;
    try {
      oin = new ObjectOutputStream(new FileOutputStream("file.txt"));
      oin.write(3);
    } catch (IOException e) {
    } finally {
      if (oin != null) oin.close();
    }
  }

  // ZipFile tests      (Jarfile Tests also test Zipfiles)

  public static void zipFileLeakExceptionalBranchBad() throws IOException {
    ZipFile j = null;
    try {
      j = new ZipFile("");
    } catch (IOException e) {
      FileOutputStream fis = new FileOutputStream("file.txt");
      // The purpose of this is to cause a leak, from when ZipFile constructor throws
    } finally {
      if (j != null) j.close();
    }
  }

  public static void zipFileNoLeakOk() throws IOException {
    ZipFile j = null;
    try {
      j = new ZipFile("");
    } finally {
      if (j != null) j.close();
    }
  }

  // Repro for facebook/infer#2106: ZipFile/JarFile constructors were not modeled as allocating
  // resources.
  public void zipFileNotClosedBad() throws IOException {
    new ZipFile("archive.zip");
  }

  public int zipFileNotClosedAfterEntriesBad() throws IOException {
    ZipFile zipFile = new ZipFile("archive.zip");
    int count = 0;
    Enumeration<? extends ZipEntry> entries = zipFile.entries();
    while (entries.hasMoreElements()) {
      entries.nextElement();
      count++;
    }
    return count;
  }

  public int zipFileReadEntryClosedOk() throws IOException {
    try (ZipFile zipFile = new ZipFile("archive.zip")) {
      ZipEntry entry = zipFile.getEntry("a.txt");
      if (entry == null) {
        return -1;
      }
      InputStream in = zipFile.getInputStream(entry);
      return in.read();
    }
  }

  public ZipFile zipFileReturnedOk() throws IOException {
    return new ZipFile("archive.zip");
  }

  // JarFile tests

  public void jarFileNotClosedAfterGetManifestBad() throws IOException {
    JarFile jarFile = new JarFile("archive.jar");
    jarFile.getManifest();
  }

  public void jarFileClosedAfterGetManifestOk() throws IOException {
    try (JarFile jarFile = new JarFile("archive.jar")) {
      jarFile.getManifest();
    }
  }

  public boolean jarFileClosedOk() {
    JarFile jarFile = null;
    try {
      jarFile = new JarFile("");
    } catch (IOException e) {
    } finally {
      try {
        if (jarFile != null) {
          jarFile.close();
        }
      } catch (IOException e) {
      }
    }
    return false;
  }

  public boolean jarFileNotClosedBad() {
    JarFile jarFile = null;
    try {
      jarFile = new JarFile("");
    } catch (IOException e) {
    }
    return false;
  }

  // FileInputStream tests

  public void fileInputStreamNotClosedAfterReadBad() {
    FileInputStream fis;
    try {
      fis = new FileInputStream("file.txt");
      fis.read();
      fis.close();
    } catch (IOException e) {
    }
  }

  public void fileInputStreamClosedOk() throws IOException {
    FileInputStream fis = null;
    try {
      fis = new FileInputStream("file.txt");
      fis.available();
    } catch (IOException e) {
    } finally {
      if (fis != null) fis.close();
    }
  }

  // PipedInputStream tests

  public void pipedInputStreamNotClosedAfterReadBad(PipedOutputStream pout) {
    PipedInputStream pin;
    try {
      pin = new PipedInputStream(pout);
      int data = pin.read();
      pin.close();
    } catch (IOException e) {
    }
  }

  public void pipedInputStreamClosedOk(PipedOutputStream pout) throws IOException {
    PipedInputStream pin = null;
    try {
      pin = new PipedInputStream(pout);
      int data = pin.read();
    } catch (IOException e) {
    } finally {
      if (pin != null) pin.close();
    }
  }

  public void pipedInputStreamNotClosedAfterConnectBad(PipedOutputStream pout) {
    PipedInputStream pin;
    try {
      pin = new PipedInputStream();
      pin.connect(pout);
      pin.close();
    } catch (IOException e) {
    }
  }

  // PipedOutputStream tests

  public void pipedOutputStreamNotClosedAfterWriteBad() {
    byte[] arr = {1, 2, 3, 4, 5};
    PipedOutputStream pout;
    try {
      pout = new PipedOutputStream();
      pout.write(arr);
      pout.close();
    } catch (IOException e) {
    }
  }

  public void pipedOutputStreamClosedOk(PipedInputStream pin) throws IOException {
    PipedOutputStream pout = null;
    try {
      pout = new PipedOutputStream(pin);
      pout.flush();
    } catch (IOException e) {
    } finally {
      if (pout != null) pout.close();
    }
  }

  public void pipedOutputStreamNotClosedAfterConnectBad(PipedInputStream pin) {
    PipedOutputStream pout;
    try {
      pout = new PipedOutputStream();
      pout.connect(pin);
      pout.close();
    } catch (IOException e) {
    }
  }

  // ObjectOutputStream tests

  public void objectOutputStreamNotClosedAfterWriteBad() {
    byte[] arr = {1, 2, 3, 4, 5};
    ObjectOutputStream oout;
    try {
      oout = new ObjectOutputStream(new FileOutputStream("file.txt"));
      oout.write(arr);
      oout.close();
    } catch (IOException e) {
    }
  }

  public void objectOutputStreamClosedOk() throws IOException {
    ObjectOutputStream oout = null;
    FileOutputStream fis = new FileOutputStream("file.txt");
    try {
      oout = new ObjectOutputStream(fis);
      oout.flush();
    } catch (IOException e) {
    } finally {
      if (oout != null) {
        oout.close();
      } else {
        fis.close();
      }
    }
  }

  // ObjectInputStream tests

  public void objectInputStreamNotClosedAfterReadBad() {
    ObjectInputStream oin;
    try {
      oin = new ObjectInputStream(new FileInputStream("file.txt"));
      oin.read();
      oin.close();
    } catch (IOException e) {
    }
  }

  public void objectInputStreamClosedOk() throws IOException {
    ObjectInputStream oin = null;
    FileInputStream fis = new FileInputStream("file.txt");
    try {
      oin = new ObjectInputStream(fis);
      int a = oin.available();
    } catch (IOException e) {
    } finally {
      if (oin != null) {
        oin.close();
      } else {
        fis.close();
      }
    }
  }

  public void objectInputStreamNotClosedBad() throws IOException {
    ObjectInputStream oin = null;
    FileInputStream fis = new FileInputStream("file.txt");
    try {
      oin = new ObjectInputStream(fis);
      int a = oin.available();
    } catch (IOException e) {
    } finally {
      fis.close();
    }
  }

  public Object objectInputStreamNotClosedAfterReadObjectBad(InputStream in)
      throws IOException, ClassNotFoundException {
    ObjectInputStream oin = new ObjectInputStream(in);
    return oin.readObject();
  }

  public void objectInputStreamNotClosedOnReadObjectExceptionBad(InputStream in)
      throws ClassNotFoundException {
    ObjectInputStream oin;
    try {
      oin = new ObjectInputStream(in);
      oin.readObject();
      oin.close();
    } catch (IOException e) {
    }
  }

  public int objectInputStreamNotClosedAfterReadIntBad(InputStream in) throws IOException {
    ObjectInputStream oin = new ObjectInputStream(in);
    return oin.readInt();
  }

  public Object objectInputStreamReadObjectClosedOk(InputStream in)
      throws IOException, ClassNotFoundException {
    try (ObjectInputStream oin = new ObjectInputStream(in)) {
      oin.readInt();
      return oin.readObject();
    }
  }

  public void objectOutputStreamNotClosedAfterWriteObjectBad(OutputStream out, Object obj)
      throws IOException {
    ObjectOutputStream oout = new ObjectOutputStream(out);
    oout.writeObject(obj);
  }

  public void objectOutputStreamNotClosedOnWriteObjectExceptionBad(OutputStream out, Object obj) {
    ObjectOutputStream oout;
    try {
      oout = new ObjectOutputStream(out);
      oout.writeObject(obj);
      oout.close();
    } catch (IOException e) {
    }
  }

  public void objectOutputStreamNotClosedAfterWriteUTFBad(OutputStream out) throws IOException {
    ObjectOutputStream oout = new ObjectOutputStream(out);
    oout.writeUTF("hello");
  }

  public void objectOutputStreamWriteObjectClosedOk(OutputStream out, Object obj)
      throws IOException {
    try (ObjectOutputStream oout = new ObjectOutputStream(out)) {
      oout.writeUTF("hello");
      oout.writeObject(obj);
    }
  }

  // JarInputStream tests

  public static void jarInputStreamNoLeakOk() throws IOException {
    FileInputStream fos = new FileInputStream("");
    try {
      JarInputStream g = new JarInputStream(fos);
      g.close();
    } catch (IOException e) {
      fos.close();
    }
  }

  public static void jarInputStreamLeakBad() throws IOException {
    FileInputStream fos = new FileInputStream("");
    try {
      JarInputStream g = new JarInputStream(fos); //  Testing exceptional condition in constructor
      g.close();
    } catch (IOException e) {
      // fos.close();
    }
  }

  public static void nestedJarInputStreamBad(File file) throws IOException {
    JarInputStream g = new JarInputStream(new FileInputStream(file));
    g.close();
  }

  // JarOutputStream tests

  public static void jarOutputStreamNoLeakOk() throws IOException {
    FileOutputStream fos = new FileOutputStream("");
    try {
      JarOutputStream g = new JarOutputStream(fos);
      g.close();
    } catch (IOException e) {
      fos.close();
    }
  }

  public static void jarOutputStreamLeakBad() throws IOException {
    FileOutputStream fos = new FileOutputStream("");
    try {
      JarOutputStream g = new JarOutputStream(fos); //  Testing exceptional condition in constructor
      g.close();
    } catch (IOException e) {
      // fos.close();
    }
  }

  public static void nestedJarOutputStreamBad() throws IOException {
    JarOutputStream g = new JarOutputStream(new FileOutputStream("file.txt"));
    g.close();
  }

  // Socket tests

  // Repro for facebook/infer#2120 / former FN_socketNotClosedBad: Socket constructors
  // were not modeled as allocating resources.
  public void socketNotClosedBad() {
    Socket socket = new Socket();
  }

  public void socketNotClosedAfterGetOutputStreamWriteBad() throws IOException {
    Socket socket = new Socket("localhost", 8080);
    socket.getOutputStream().write(42);
  }

  public void socketClosedOk() throws IOException {
    Socket socket = new Socket();
    socket.close();
  }

  public void socketClosedAfterGetOutputStreamWriteOk() throws IOException {
    Socket socket = null;
    try {
      socket = new Socket("localhost", 8080);
      socket.getOutputStream().write(42);
    } finally {
      if (socket != null) socket.close();
    }
  }

  // Socket InputStream tests
  //
  // Former FN_socketInputStreamNotClosedBad: getInputStream() was skipped, so the returned stream
  // was not a tracked resource. The socket is allocated here so it dies with the stream; a
  // caller-owned socket stays reachable, and closing that socket releases the stream.

  public int socketInputStreamNotClosedBad() throws IOException {
    Socket socket = new Socket();
    InputStream stream = socket.getInputStream();
    return stream.read();
  }

  public void socketInputStreamClosedOk() throws IOException {
    Socket socket = new Socket();
    try {
      InputStream stream = socket.getInputStream();
      stream.close();
    } finally {
      socket.close();
    }
  }

  public void socketInputStreamClosedByStreamOk() throws IOException {
    Socket socket = new Socket();
    InputStream stream = socket.getInputStream();
    stream.close();
  }

  public void socketInputStreamClosedBySocketOk() throws IOException {
    Socket socket = new Socket();
    try {
      InputStream stream = socket.getInputStream();
      ignore(stream);
    } finally {
      socket.close();
    }
  }

  public int socketInputStreamTryWithResourcesOk() throws IOException {
    try (Socket socket = new Socket()) {
      InputStream stream = socket.getInputStream();
      return stream.read();
    }
  }

  // Socket OutputStream tests
  //
  // Former FN_socketOutputStreamNotClosedBad: getOutputStream() was skipped, so the returned
  // stream was not a tracked resource.

  public void socketOutputStreamNotClosedBad() throws IOException {
    Socket socket = new Socket();
    OutputStream stream = socket.getOutputStream();
    stream.write(10);
  }

  public void socketOutputStreamClosedOk() throws IOException {
    Socket socket = new Socket();
    try {
      OutputStream stream = socket.getOutputStream();
      stream.close();
    } finally {
      socket.close();
    }
  }

  public void socketOutputStreamClosedByStreamOk() throws IOException {
    Socket socket = new Socket();
    OutputStream stream = socket.getOutputStream();
    stream.close();
  }

  public void socketOutputStreamClosedBySocketOk() throws IOException {
    Socket socket = new Socket();
    try {
      OutputStream stream = socket.getOutputStream();
      ignore(stream);
    } finally {
      socket.close();
    }
  }

  public void socketOutputStreamTryWithResourcesOk() throws IOException {
    try (Socket socket = new Socket()) {
      OutputStream stream = socket.getOutputStream();
      stream.write(10);
    }
  }

  // DatagramSocket holds a native socket until close(). Constructors were not modeled, and
  // send/receive/connect were unknown, so Pulse dropped the socket.

  public void datagramSocketNotClosedBad() throws SocketException {
    new DatagramSocket();
  }

  public void datagramSocketNotClosedAfterReceiveBad() throws IOException {
    DatagramSocket socket = new DatagramSocket();
    socket.receive(new DatagramPacket(new byte[8], 8));
  }

  public void datagramSocketNotClosedAfterDisconnectBad() throws SocketException {
    DatagramSocket socket = new DatagramSocket();
    socket.disconnect();
  }

  public void datagramSocketClosedAfterReceiveOk() throws IOException {
    DatagramSocket socket = new DatagramSocket();
    try {
      socket.receive(new DatagramPacket(new byte[8], 8));
    } finally {
      socket.close();
    }
  }

  public void datagramSocketTryWithResourcesOk() throws IOException {
    try (DatagramSocket socket = new DatagramSocket()) {
      socket.send(new DatagramPacket(new byte[1], 1));
    }
  }

  public DatagramSocket datagramSocketReturnedOk() throws SocketException {
    return new DatagramSocket();
  }

  // ServerSocket tests

  // Repro for facebook/infer#2105: ServerSocket constructors were not modeled as allocating
  // resources.
  public void serverSocketNotClosedBad() throws IOException {
    new ServerSocket(0);
  }

  public void serverSocketNotClosedAfterAcceptBad() throws IOException {
    ServerSocket listener = new ServerSocket(0);
    Socket socket = listener.accept();
    socket.close();
  }

  public void serverSocketClosedAfterAcceptOk() throws IOException {
    ServerSocket listener = new ServerSocket(0);
    try {
      Socket socket = listener.accept();
      socket.close();
    } finally {
      listener.close();
    }
  }

  // Socket returned by ServerSocket.accept() is itself a resource. Closing only the listener
  // must still report the accepted socket.
  public void serverSocketAcceptNotClosedBad() throws IOException {
    ServerSocket listener = new ServerSocket(0);
    try {
      Socket socket = listener.accept();
    } finally {
      listener.close();
    }
  }

  public void serverSocketAcceptClosedOk() throws IOException {
    ServerSocket listener = new ServerSocket(0);
    try {
      Socket socket = listener.accept();
      socket.close();
    } finally {
      listener.close();
    }
  }

  public void serverSocketAcceptTryWithResourcesOk() throws IOException {
    try (ServerSocket listener = new ServerSocket(0)) {
      try (Socket socket = listener.accept()) {
      }
    }
  }

  public void FN_serverSocketNotClosedBad() throws IOException {
    ServerSocket listener = new ServerSocket(9090);
    while (true) {
      Socket socket = listener.accept();
      try {
        PrintWriter out = new PrintWriter(socket.getOutputStream(), true);
        out.println("");
      } finally {
        socket.close();
      }
      listener.close();
    }
  }

  public void serverSocketClosedOk() throws IOException {
    ServerSocket socket = new ServerSocket();
    socket.close();
  }

  public void serverSocketWithSocketClosedOk() throws IOException {
    ServerSocket listener = new ServerSocket(9090);
    try {
      while (true) {
        Socket socket = listener.accept();
        PrintWriter out = null;
        try {
          out = new PrintWriter(socket.getOutputStream(), true);
          out.println("");
        } finally {
          // PrintWriter.close() may throw; still close the accepted socket.
          try {
            if (out != null) {
              out.close();
            }
          } finally {
            socket.close();
          }
        }
      }
    } finally {
      listener.close();
    }
  }

  // print, println, printf, format, append, writeBytes and checkError do not close a PrintStream.
  // Left unknown, Pulse drops the stream as soon as one of them is called, so not closing it is
  // missed.

  public void printStreamNotClosedAfterPrintBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.print("a");
  }

  public void printStreamNotClosedAfterPrintlnBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.println("a");
  }

  public void printStreamNotClosedAfterPrintfBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.printf("%d", 1);
  }

  public void printStreamNotClosedAfterFormatBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.format("%d", 1);
  }

  public void printStreamNotClosedAfterAppendBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.append("a");
  }

  public void printStreamNotClosedAfterWriteBytesBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.writeBytes(new byte[] {1, 2, 3});
  }

  public void printStreamNotClosedAfterCheckErrorBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.checkError();
  }

  public void printStreamWrappingStreamNotClosedBad() throws IOException {
    PrintStream stream = new PrintStream(new FileOutputStream("file.txt"));
    stream.println("a");
  }

  public void printStreamNotClosedAfterAppendPrintlnBad() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.append("a").println("b");
  }

  public void printStreamTemporaryNotClosedBad() throws IOException {
    new PrintStream("file.txt").println("a");
  }

  public void printStreamClosedInFinallyOk() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    try {
      stream.println("a");
      stream.printf("%d", 1);
    } finally {
      stream.close();
    }
  }

  public void printStreamTryWithResourcesOk() throws IOException {
    try (PrintStream stream = new PrintStream(new FileOutputStream("file.txt"))) {
      stream.append("a").println("b");
      stream.checkError();
    }
  }

  public PrintStream printStreamReturnedOk() throws IOException {
    PrintStream stream = new PrintStream("file.txt");
    stream.print("a");
    return stream;
  }

  // URLClassLoader tests

  public void urlClassLoaderNotClosedBad(URL[] urls) {
    URLClassLoader loader = new URLClassLoader(urls);
  }

  public void urlClassLoaderNewInstanceNotClosedBad(URL[] urls) {
    URLClassLoader loader = URLClassLoader.newInstance(urls);
    loader.getURLs();
  }

  public void urlClassLoaderNotClosedAfterFindResourceBad(URL[] urls) {
    URLClassLoader loader = new URLClassLoader(urls);
    loader.findResource("resource.txt");
  }

  public void urlClassLoaderNotClosedOnLoadClassExceptionBad(URL[] urls) {
    try {
      URLClassLoader loader = new URLClassLoader(urls);
      loader.loadClass("com.example.Foo");
      loader.close();
    } catch (IOException | ClassNotFoundException e) {
    }
  }

  public void urlClassLoaderNotClosedOnFindResourcesExceptionBad(URL[] urls) {
    try {
      URLClassLoader loader = new URLClassLoader(urls);
      loader.findResources("resource.txt");
      loader.close();
    } catch (IOException e) {
    }
  }

  public void urlClassLoaderTryWithResourcesOk(URL[] urls)
      throws IOException, ClassNotFoundException {
    try (URLClassLoader loader = new URLClassLoader(urls)) {
      loader.findResource("resource.txt");
      loader.loadClass("com.example.Foo");
    }
  }

  public URLClassLoader urlClassLoaderReturnedOk(URL[] urls) {
    return URLClassLoader.newInstance(urls);
  }

  // Selector.open returns a fresh selector that owns a native poll handle until close().
  // Left unknown, Pulse never allocates it, and select/keys/wakeup drop it, so not closing the
  // selector is missed.

  public void selectorOpenNotClosedBad() throws IOException {
    Selector.open();
  }

  public void selectorNotClosedAfterSelectBad() throws IOException {
    Selector selector = Selector.open();
    selector.select();
  }

  public void selectorNotClosedAfterSelectNowBad() throws IOException {
    Selector selector = Selector.open();
    selector.selectNow();
  }

  public void selectorNotClosedAfterKeysBad() throws IOException {
    Selector selector = Selector.open();
    selector.keys();
  }

  public void selectorNotClosedOnSelectExceptionBad() throws IOException {
    Selector selector = Selector.open();
    selector.select();
    selector.close();
  }

  public void selectorClosedAfterSelectOk() throws IOException {
    Selector selector = Selector.open();
    try {
      selector.select();
    } finally {
      selector.close();
    }
  }

  public void selectorTryWithResourcesOk() throws IOException {
    try (Selector selector = Selector.open()) {
      selector.selectNow();
    }
  }

  public void selectorWakeupClosedOk() throws IOException {
    Selector selector = Selector.open();
    selector.wakeup().close();
  }

  public Selector selectorReturnedOk() throws IOException {
    return Selector.open();
  }

  // Pipe.open returns a pipe whose source and sink channels own native file descriptors until
  // close(). Pipe itself is not Closeable. Left unknown, Pulse never allocates the channels, so
  // not closing them is missed. source() and sink() return the same channels that open() created.

  public void pipeOpenNotClosedBad() throws IOException {
    Pipe.open();
  }

  public void pipeSourceNotClosedAfterReadBad() throws IOException {
    Pipe pipe = Pipe.open();
    ByteBuffer buffer = ByteBuffer.allocate(8);
    pipe.source().read(buffer);
  }

  public void pipeSinkNotClosedAfterWriteBad() throws IOException {
    Pipe pipe = Pipe.open();
    ByteBuffer buffer = ByteBuffer.allocate(8);
    pipe.sink().write(buffer);
  }

  public void pipeNotClosedOnWriteExceptionBad() throws IOException {
    Pipe pipe = Pipe.open();
    ByteBuffer buffer = ByteBuffer.allocate(8);
    pipe.sink().write(buffer);
    pipe.source().close();
    pipe.sink().close();
  }

  public void pipeClosedAfterWriteOk() throws IOException {
    Pipe pipe = Pipe.open();
    try {
      ByteBuffer buffer = ByteBuffer.allocate(8);
      pipe.sink().write(buffer);
    } finally {
      // close() may throw; still close the other channel.
      try {
        pipe.source().close();
      } finally {
        pipe.sink().close();
      }
    }
  }

  public void pipeTryWithResourcesOk() throws IOException {
    Pipe pipe = Pipe.open();
    try (Pipe.SourceChannel source = pipe.source();
        Pipe.SinkChannel sink = pipe.sink()) {
      ByteBuffer buffer = ByteBuffer.allocate(8);
      sink.write(buffer);
    }
  }

  public void pipeSourceClosedOnceOk() throws IOException {
    Pipe pipe = Pipe.open();
    Pipe.SourceChannel source = pipe.source();
    try {
      source.close();
    } finally {
      pipe.sink().close();
    }
    // source() returns the channel already closed above.
    pipe.source();
  }

  public Pipe pipeReturnedOk() throws IOException {
    return Pipe.open();
  }

  // SocketChannel.open and ServerSocketChannel.open return a channel that owns a native socket
  // until close(), and ServerSocketChannel.accept returns a fresh SocketChannel. Left unknown,
  // Pulse never allocates them, and connect/read/configureBlocking drop them, so not closing the
  // channel is missed.

  public void socketChannelOpenNotClosedBad() throws IOException {
    SocketChannel.open();
  }

  public void socketChannelNotClosedAfterConnectBad(InetSocketAddress address) throws IOException {
    SocketChannel channel = SocketChannel.open();
    channel.connect(address);
  }

  public void socketChannelNotClosedAfterReadBad(InetSocketAddress address) throws IOException {
    SocketChannel channel = SocketChannel.open(address);
    ByteBuffer buffer = ByteBuffer.allocate(8);
    channel.read(buffer);
  }

  public void socketChannelNotClosedAfterConfigureBlockingBad() throws IOException {
    SocketChannel channel = SocketChannel.open();
    channel.configureBlocking(false);
  }

  public void socketChannelNotClosedOnWriteExceptionBad(InetSocketAddress address)
      throws IOException {
    SocketChannel channel = SocketChannel.open(address);
    ByteBuffer buffer = ByteBuffer.allocate(8);
    channel.write(buffer);
    channel.close();
  }

  public void socketChannelClosedAfterWriteOk(InetSocketAddress address) throws IOException {
    SocketChannel channel = SocketChannel.open(address);
    try {
      ByteBuffer buffer = ByteBuffer.allocate(8);
      channel.write(buffer);
    } finally {
      channel.close();
    }
  }

  public void socketChannelTryWithResourcesOk(InetSocketAddress address) throws IOException {
    try (SocketChannel channel = SocketChannel.open()) {
      channel.configureBlocking(true);
      channel.connect(address);
    }
  }

  public SocketChannel socketChannelReturnedOk(InetSocketAddress address) throws IOException {
    return SocketChannel.open(address);
  }

  public void serverSocketChannelOpenNotClosedBad() throws IOException {
    ServerSocketChannel.open();
  }

  public void serverSocketChannelNotClosedAfterBindBad(InetSocketAddress address)
      throws IOException {
    ServerSocketChannel server = ServerSocketChannel.open();
    server.bind(address);
  }

  public void serverSocketChannelAcceptNotClosedBad(ServerSocketChannel server)
      throws IOException {
    server.accept();
  }

  public void serverSocketChannelBindClosedOk(InetSocketAddress address) throws IOException {
    ServerSocketChannel server = ServerSocketChannel.open();
    server.bind(address).close();
  }

  public void serverSocketChannelAcceptClosedOk(ServerSocketChannel server) throws IOException {
    try (SocketChannel client = server.accept()) {
      client.isConnected();
    }
  }

  // DatagramChannel.open returns a channel that owns a native socket until close(). Left unknown,
  // Pulse never allocates it, and connect/send/receive/configureBlocking drop it, so not closing
  // the channel is missed.

  public void datagramChannelOpenNotClosedBad() throws IOException {
    DatagramChannel.open();
  }

  public void datagramChannelNotClosedAfterConnectBad(InetSocketAddress address) throws IOException {
    DatagramChannel channel = DatagramChannel.open();
    channel.connect(address);
  }

  public void datagramChannelNotClosedAfterSendBad(InetSocketAddress address) throws IOException {
    DatagramChannel channel = DatagramChannel.open();
    ByteBuffer buffer = ByteBuffer.allocate(8);
    channel.send(buffer, address);
  }

  public void datagramChannelNotClosedAfterReceiveBad() throws IOException {
    DatagramChannel channel = DatagramChannel.open();
    ByteBuffer buffer = ByteBuffer.allocate(8);
    channel.receive(buffer);
  }

  public void datagramChannelNotClosedAfterConfigureBlockingBad() throws IOException {
    DatagramChannel channel = DatagramChannel.open();
    channel.configureBlocking(false);
  }

  public void datagramChannelNotClosedOnSendExceptionBad(InetSocketAddress address)
      throws IOException {
    DatagramChannel channel = DatagramChannel.open();
    ByteBuffer buffer = ByteBuffer.allocate(8);
    channel.send(buffer, address);
    channel.close();
  }

  public void datagramChannelClosedAfterSendOk(InetSocketAddress address) throws IOException {
    DatagramChannel channel = DatagramChannel.open();
    try {
      ByteBuffer buffer = ByteBuffer.allocate(8);
      channel.send(buffer, address);
    } finally {
      channel.close();
    }
  }

  public void datagramChannelTryWithResourcesOk(InetSocketAddress address) throws IOException {
    try (DatagramChannel channel = DatagramChannel.open()) {
      channel.configureBlocking(true);
      channel.bind(address);
    }
  }

  public void datagramChannelBindDisconnectClosedOk(InetSocketAddress address) throws IOException {
    DatagramChannel channel = DatagramChannel.open();
    channel.bind(address).disconnect().close();
  }

  public DatagramChannel datagramChannelReturnedOk() throws IOException {
    return DatagramChannel.open();
  }

  // AsynchronousFileChannel.open, AsynchronousSocketChannel.open and
  // AsynchronousServerSocketChannel.open return a channel that owns a native file descriptor until
  // close(). Left unknown, Pulse never allocates it, and read/write/connect/accept/bind drop it, so
  // not closing the channel is missed.

  public void asyncFileChannelOpenNotClosedBad(Path path) throws IOException {
    AsynchronousFileChannel.open(path);
  }

  public void asyncFileChannelNotClosedAfterReadBad(Path path) throws IOException {
    AsynchronousFileChannel channel = AsynchronousFileChannel.open(path);
    channel.read(ByteBuffer.allocate(8), 0);
  }

  public void asyncFileChannelNotClosedAfterLockBad(Path path) throws IOException {
    AsynchronousFileChannel channel = AsynchronousFileChannel.open(path);
    channel.lock();
  }

  public void asyncFileChannelNotClosedAfterTruncateBad(Path path) throws IOException {
    AsynchronousFileChannel channel = AsynchronousFileChannel.open(path);
    channel.truncate(0).force(true);
  }

  public void asyncFileChannelNotClosedOnSizeExceptionBad(Path path) throws IOException {
    AsynchronousFileChannel channel = AsynchronousFileChannel.open(path);
    channel.size();
    channel.close();
  }

  public void asyncFileChannelClosedInFinallyOk(Path path) throws IOException {
    AsynchronousFileChannel channel = AsynchronousFileChannel.open(path);
    try {
      channel.write(ByteBuffer.allocate(8), 0);
      channel.size();
    } finally {
      channel.close();
    }
  }

  public void asyncFileChannelTryWithResourcesOk(Path path) throws IOException {
    try (AsynchronousFileChannel channel = AsynchronousFileChannel.open(path)) {
      channel.truncate(0).force(false);
      channel.tryLock();
    }
  }

  public AsynchronousFileChannel asyncFileChannelReturnedOk(Path path) throws IOException {
    AsynchronousFileChannel channel = AsynchronousFileChannel.open(path);
    channel.isOpen();
    return channel;
  }

  public void asyncSocketChannelOpenNotClosedBad() throws IOException {
    AsynchronousSocketChannel.open();
  }

  public void asyncSocketChannelNotClosedAfterConnectBad(InetSocketAddress address)
      throws IOException {
    AsynchronousSocketChannel channel = AsynchronousSocketChannel.open();
    channel.connect(address);
  }

  public void asyncSocketChannelNotClosedAfterWriteBad() throws IOException {
    AsynchronousSocketChannel channel = AsynchronousSocketChannel.open();
    channel.write(ByteBuffer.allocate(8));
  }

  public void asyncSocketChannelNotClosedAfterBindBad(InetSocketAddress address)
      throws IOException {
    AsynchronousSocketChannel channel = AsynchronousSocketChannel.open();
    channel.bind(address).setOption(StandardSocketOptions.TCP_NODELAY, true).shutdownOutput();
  }

  public void asyncSocketChannelClosedInFinallyOk(InetSocketAddress address) throws IOException {
    AsynchronousSocketChannel channel = AsynchronousSocketChannel.open();
    try {
      channel.connect(address);
      channel.read(ByteBuffer.allocate(8));
      channel.getRemoteAddress();
    } finally {
      channel.close();
    }
  }

  public void asyncSocketChannelTryWithResourcesOk(InetSocketAddress address) throws IOException {
    try (AsynchronousSocketChannel channel = AsynchronousSocketChannel.open()) {
      channel.bind(address).setOption(StandardSocketOptions.SO_KEEPALIVE, true);
      channel.getLocalAddress();
    }
  }

  public AsynchronousSocketChannel asyncSocketChannelReturnedOk() throws IOException {
    return AsynchronousSocketChannel.open();
  }

  public void asyncServerSocketChannelOpenNotClosedBad() throws IOException {
    AsynchronousServerSocketChannel.open();
  }

  public void asyncServerSocketChannelNotClosedAfterAcceptBad(InetSocketAddress address)
      throws IOException {
    AsynchronousServerSocketChannel channel = AsynchronousServerSocketChannel.open();
    channel.bind(address).accept();
  }

  public void asyncServerSocketChannelNotClosedAfterGetLocalAddressBad() throws IOException {
    AsynchronousServerSocketChannel channel = AsynchronousServerSocketChannel.open();
    channel.getLocalAddress();
  }

  public void asyncServerSocketChannelTryWithResourcesOk(InetSocketAddress address)
      throws IOException {
    try (AsynchronousServerSocketChannel channel = AsynchronousServerSocketChannel.open()) {
      channel.setOption(StandardSocketOptions.SO_REUSEADDR, true).bind(address);
      channel.accept();
    }
  }

  public void asyncServerSocketChannelBindClosedOk(InetSocketAddress address) throws IOException {
    AsynchronousServerSocketChannel channel = AsynchronousServerSocketChannel.open();
    channel.bind(address).close();
  }

  public AsynchronousServerSocketChannel asyncServerSocketChannelReturnedOk() throws IOException {
    return AsynchronousServerSocketChannel.open();
  }

  // WatchService and FileSystems.newFileSystem tests

  public void watchServiceNotClosedBad() throws IOException {
    WatchService ws = FileSystems.getDefault().newWatchService();
  }

  public void watchServiceNotClosedAfterPollBad() throws IOException {
    WatchService ws = FileSystems.getDefault().newWatchService();
    ws.poll();
  }

  public void watchServiceNotClosedOnTakeExceptionBad() {
    WatchService ws;
    try {
      ws = FileSystems.getDefault().newWatchService();
      ws.take();
      ws.close();
    } catch (IOException | InterruptedException e) {
    }
  }

  public void watchServiceNotClosedOnTimedPollExceptionBad() {
    WatchService ws;
    try {
      ws = FileSystems.getDefault().newWatchService();
      ws.poll(1, TimeUnit.SECONDS);
      ws.close();
    } catch (IOException | InterruptedException e) {
    }
  }

  public void watchServiceTryWithResourcesOk() throws IOException, InterruptedException {
    try (WatchService ws = FileSystems.getDefault().newWatchService()) {
      ws.poll();
      ws.take();
    }
  }

  public WatchService watchServiceReturnedOk() throws IOException {
    return FileSystems.getDefault().newWatchService();
  }

  public void fileSystemNotClosedBad(URI uri, Map<String, ?> env) throws IOException {
    FileSystem fs = FileSystems.newFileSystem(uri, env);
    fs.getPath("/foo");
  }

  public void fileSystemPathNotClosedBad(Path zipPath) throws IOException {
    FileSystem fs = FileSystems.newFileSystem(zipPath);
    fs.isOpen();
  }

  public void fileSystemTryWithResourcesOk(URI uri, Map<String, ?> env) throws IOException {
    try (FileSystem fs = FileSystems.newFileSystem(uri, env)) {
      fs.getPath("/foo");
      fs.isOpen();
    }
  }

  public void fileSystemDefaultNotClosedOk() {
    FileSystem fs = FileSystems.getDefault();
    fs.getPath("/foo");
  }

  public void fileSystemNewWatchServiceBothClosedOk(Path zipPath) throws IOException {
    try (FileSystem fs = FileSystems.newFileSystem(zipPath);
        WatchService ws = fs.newWatchService()) {
      ws.poll();
    }
  }

  // HttpURLConnection

  public void openHttpURLConnectionDisconnectedOk() throws IOException {
    String content = "TEXT";
    DataOutputStream outputStream = null;
    HttpURLConnection connection = null;
    URL address = new URL("http://www.facebook.com");
    connection = (HttpURLConnection) address.openConnection();
    try {
      outputStream = new DataOutputStream(connection.getOutputStream());
      outputStream.writeBytes(content);
      outputStream.flush();

    } finally {
      connection.disconnect();
    }
  }

  public void FN_openHttpURLConnectionNotDisconnectedBad() throws IOException {
    String content = "TEXT";
    DataOutputStream outputStream = null;
    HttpURLConnection connection = null;
    URL address = new URL("http://www.facebook.com");
    connection = (HttpURLConnection) address.openConnection();

    outputStream = new DataOutputStream(connection.getOutputStream());
    outputStream.writeBytes(content);
  }

  public void FN_openHttpsURLConnectionNotDisconnectedBad() throws IOException {
    HttpsURLConnection connection = null;
    URL address = new URL("https://www.facebook.com");
    connection = (HttpsURLConnection) address.openConnection();
  }

  public void openHttpsURLConnectionDisconnectedOk() throws IOException {
    HttpsURLConnection connection = null;
    URL address = new URL("https://www.facebook.com");
    connection = (HttpsURLConnection) address.openConnection();
    connection.disconnect();
  }

  public void closedWithCloseablesOk() throws IOException {
    FileInputStream fs = new FileInputStream("file.txt");
    try {
      fs.read();
    } finally {
      Closeables.close(fs, false);
    }
  }

  public void closedQuietlyWithCloseablesOk() throws IOException {
    FileInputStream fs = new FileInputStream("file.txt");
    try {
      fs.read();
    } finally {
      Closeables.closeQuietly(fs);
    }
  }

  public void closeNullWithCloseablesOk() throws IOException {
    FileInputStream fs = null;
    try {
      fs = new FileInputStream("file.txt");
    } finally {
      Closeables.close(fs, true);
    }
  }

  public void closeNullQuietlyWithCloseablesOk() throws IOException {
    FileInputStream fs = null;
    try {
      fs = new FileInputStream("file.txt");
    } finally {
      Closeables.closeQuietly(fs);
    }
  }

  private static void myClose(Closeable closeable, boolean swallowIOException) throws IOException {
    if (closeable == null) {
      return;
    }
    try {
      closeable.close();
    } catch (IOException e) {
      if (!swallowIOException) {
        throw e;
      }
    }
  }

  public void closeWithCloseablesNestedAllocOk() throws IOException {
    BufferedInputStream b = null;
    try {
      b = new BufferedInputStream(new FileInputStream("file.txt"));
    } finally {
      myClose(b, false);
    }
  }

  // JsonParser tests

  public void FN_parseFromStringAndNotCloseBad(JsonFactory factory) throws IOException {
    UTF8StreamJsonParser parser = null;
    try {
      parser = (UTF8StreamJsonParser) factory.createParser(new File("[]"));
      Object o = parser.readValueAs(Object.class);
      ignore(o);
    } catch (Exception e) {
    } finally {
    }
  }

  public void parseFromInputStreamAndCloseOk(JsonFactory factory) throws IOException {
    JsonParser parser = null;
    FileInputStream in = null;
    try {
      in = new FileInputStream("");
      parser = factory.createParser(in);
      Object o = parser.readValueAs(Object.class);
      ignore(o);
    } catch (Exception e) {
    } finally {
      if (in != null) in.close();
    }
    // parser does not own a resources which is closed externally
  }

  public void FN_parseFromInputStreamAndLeakBad(JsonFactory factory) throws IOException {
    JsonParser parser = null;
    FileInputStream in = null;
    try {
      in = new FileInputStream("");
      parser = factory.createParser(in);
      Object o = parser.readValueAs(Object.class);
      ignore(o);
    } catch (Exception e) {
    } finally {
      if (parser != null) parser.close();
    }
    // parser does not own a resource which is leaked
  }

  private void ignore(Object o) {}

  // Installation.java examples. Even the fix was a fp for a while
  // for several reasons, so this test is just to make sure it remains
  // banished forever

  private String readInstallationFileOk(File installation) throws IOException {
    RandomAccessFile f = new RandomAccessFile(installation, "r");
    try {
      byte[] bytes = new byte[(int) f.length()];
      f.readFully(bytes);
      return new String(bytes);
    } finally {
      f.close();
    }
  }

  private String readInstallationFileBad(File installation) throws IOException {
    RandomAccessFile f = new RandomAccessFile(installation, "r");
    byte[] bytes = new byte[(int) f.length()];
    f.readFully(bytes);
    f.close();
    return new String(bytes);
  }

  // RandomAccessFile reads, writes and seeks may throw IOException and do not close the file.

  public void randomAccessFileNotClosedAfterLengthBad(File file) throws IOException {
    RandomAccessFile f = new RandomAccessFile(file, "r");
    f.length();
  }

  public void randomAccessFileNotClosedOnWriteExceptionBad(File file) throws IOException {
    RandomAccessFile f = new RandomAccessFile(file, "rw");
    f.seek(f.length());
    f.writeInt(42);
    f.close();
  }

  public long randomAccessFileClosedAfterWriteOk(File file) throws IOException {
    RandomAccessFile f = new RandomAccessFile(file, "rw");
    try {
      f.seek(f.length());
      f.writeInt(42);
      return f.getFilePointer();
    } finally {
      f.close();
    }
  }

  private int readConfigCloseStreamOk(String mTurnConfigUrl) {
    try {
      URL url = new URL(mTurnConfigUrl);
      URLConnection connection = url.openConnection();
      InputStream stream = connection.getInputStream();
      try {
        return stream.read();
      } finally {
        stream.close();
      }
    } catch (Exception e) {
    }
    return 0;
  }

  private int FN_readConfigNotCloseStreamBad(String mTurnConfigUrl) {
    try {
      URL url = new URL(mTurnConfigUrl);
      URLConnection connection = url.openConnection();
      InputStream stream = connection.getInputStream();
      return stream.read();
    } catch (Exception e) {
    }
    return 0;
  }

  private void FN_readConfigNotClosedBad(String mTurnConfigUrl) {
    try {
      URL url = new URL(mTurnConfigUrl);
      URLConnection connection = url.openConnection();
      ignore(connection);
    } catch (Exception e) {
    }
  }

  // TypedArray

  public void themeObtainTypedArrayAndRecycleOk(Resources.Theme theme) {
    TypedArray array = theme.obtainStyledAttributes(new int[] {});
    ignore(array);
    array.recycle();
  }

  public void FN_themeObtainTypedArrayAndLeakBad(Resources.Theme theme) {
    TypedArray array = theme.obtainStyledAttributes(new int[] {});
    ignore(array);
  }

  public void activityObtainTypedArrayAndRecycleOk(Activity activity) {
    TypedArray array = activity.obtainStyledAttributes(new int[] {});
    ignore(array);
    array.recycle();
  }

  public void FN_activityObtainTypedArrayAndLeakBad(Activity activity) {
    TypedArray array = activity.obtainStyledAttributes(new int[] {});
    ignore(array);
  }

  public void contextObtainTypedArrayAndRecycleOk(Context context) {
    TypedArray array = context.obtainStyledAttributes(new int[] {});
    ignore(array);
    array.recycle();
  }

  public void FN_contextObtainTypedArrayAndLeakBad(Context context) {
    TypedArray array = context.obtainStyledAttributes(new int[] {});
    ignore(array);
  }

  // FileChannel

  // Repro for facebook/infer#2103: the stream behind a FileChannel was not tracked.
  void copyFileLeakBad(File src, File dst) throws IOException {
    FileChannel inChannel = new FileInputStream(src).getChannel();
    FileChannel outChannel = new FileOutputStream(dst).getChannel();
    try {
      inChannel.transferTo(0, inChannel.size(), outChannel);
    } finally {
      if (inChannel != null) inChannel.close();
      if (outChannel != null) outChannel.close();
    }
  }

  void copyFileCloseOk(File src, File dst) throws IOException {
    FileChannel inChannel = new FileInputStream(src).getChannel();
    try {
      ignore(inChannel);
    } finally {
      inChannel.close();
    }
  }

  void channelNotClosedBad(File src) throws IOException {
    FileChannel channel = new FileInputStream(src).getChannel();
    if (channel == null) {
      throw new IOException();
    }
  }

  void randomAccessFileChannelNotClosedBad(File src) throws IOException {
    RandomAccessFile file = new RandomAccessFile(src, "r");
    FileChannel channel = file.getChannel();
    if (channel == null) {
      throw new IOException();
    }
  }

  long streamClosedAfterGetChannelOk(File src) throws IOException {
    FileInputStream in = new FileInputStream(src);
    try {
      return in.getChannel().size();
    } finally {
      in.close();
    }
  }

  long randomAccessFileChannelClosedOk(File src) throws IOException {
    RandomAccessFile file = new RandomAccessFile(src, "r");
    FileChannel channel = file.getChannel();
    try {
      return channel.size();
    } finally {
      channel.close();
    }
  }

  void copyFileTryWithResourcesOk(File src, File dst) throws IOException {
    try (FileChannel inChannel = new FileInputStream(src).getChannel();
        FileChannel outChannel = new FileOutputStream(dst).getChannel()) {
      inChannel.transferTo(0, inChannel.size(), outChannel);
    }
  }

  FileChannel returnChannelOk(File src) throws IOException {
    return new FileInputStream(src).getChannel();
  }

  protected long checkNotNullCauseNoLeakOk(URL mUrl) throws IOException {
    URL url = new URL("http://www.facebook.com");
    HttpURLConnection serverConnection =
        (HttpURLConnection) Preconditions.checkNotNull(url.openConnection());
    try {
      ignore(serverConnection);
    } catch (NumberFormatException nfe) {
    } finally {
      serverConnection.disconnect();
    }
    return 0;
  }

  void scannerNotClosedBad() throws IOException {
    Scanner scanner = new Scanner(new FileInputStream("file.txt"));
  }

  void scannerClosedOk() throws IOException {
    Scanner scanner = new Scanner(new FileInputStream("file.txt"));
    scanner.close();
  }

  void scannerNotClosedAfterNextLineBad() throws IOException {
    Scanner scanner = new Scanner(new FileInputStream("file.txt"));
    if (scanner.hasNextLine()) {
      scanner.nextLine();
    }
  }

  void scannerNotClosedAfterNextIntBad() throws IOException {
    Scanner scanner = new Scanner(new FileInputStream("file.txt"));
    scanner.nextInt();
  }

  void scannerNotClosedAfterUseDelimiterBad() throws IOException {
    Scanner scanner = new Scanner(new FileInputStream("file.txt")).useDelimiter(",");
    scanner.next();
  }

  void scannerClosedAfterUseDelimiterAndNextLineOk() throws IOException {
    try (Scanner scanner = new Scanner(new FileInputStream("file.txt")).useDelimiter(",")) {
      if (scanner.hasNextLine()) {
        scanner.nextLine();
      }
    }
  }

  void processDestroyedOk() {
    Process process = null;
    try {
      process = Runtime.getRuntime().exec("");
    } catch (IOException e) {
    } finally {
      process.destroy(); // NPE ?
    }
  }

  void processForciblyDestroyedOk() throws IOException {
    Process process = null;
    try {
      process = Runtime.getRuntime().exec("");
    } finally {
      ignore(process.destroyForcibly());
    }
  }

  class Container {
    FileInputStream inputStream;
  }

  native Container load(FileInputStream inputStream);

  public Container resourceReturnedIndirectlyOk() {
    FileInputStream inputStream;
    Container container = null;
    try {
      inputStream = new FileInputStream("pif.txt");
      container = load(inputStream);
    } catch (FileNotFoundException e) {
      return null;
    }
    return container;
  }

  native void unknownClose(Closeable c);

  public void resourceClosedBySkippedMethodOk() {
    FileInputStream inputStream = null;
    try {
      inputStream = new FileInputStream("pif.txt");
    } catch (FileNotFoundException e) {
      return;
    } finally {
      unknownClose(inputStream);
    }
  }

  public int tryWithResourceOk() {
    try (FileInputStream inputStream = new FileInputStream("paf.txt")) {
      return inputStream.read();
    } catch (IOException e) {
      return 0;
    }
  }

  public InputStreamReader withCharsetOk(URLConnection urlConnection) {
    InputStreamReader reader = null;
    try {
      reader = new InputStreamReader(urlConnection.getInputStream(), "iso-8859-1");
    } catch (Exception e) {
      return null;
    } finally {
      if (reader != null) {
        try {
          reader.close();
        } catch (IOException e) {
          // do nothing
        }
      }
    }
    return reader;
  }

  // getInputStream may throw IOException, and the archive is then never closed.
  public void withZipFileBad() throws IOException {
    ZipFile f = new ZipFile("hi");
    InputStream s = f.getInputStream(f.getEntry("there"));
    if (s != null) s.toString();
    f.close();
  }

  // Deflater and Inflater hold native memory that is only released by end().

  public void deflaterLeakBad() {
    Deflater comp = new Deflater();
  }

  public void deflaternoLeakOk() {
    Deflater comp = new Deflater();
    comp.end();
  }

  public void inflaterLeakBad() {
    Inflater decomp = new Inflater();
  }

  public void inflaterNoLeakOk() {
    Inflater decomp = new Inflater();
    decomp.end();
  }

  public byte[] compressNotEndedBad(byte[] input) {
    Deflater comp = new Deflater(Deflater.BEST_COMPRESSION);
    comp.setInput(input);
    comp.finish();
    byte[] output = new byte[input.length + 64];
    int length = comp.deflate(output);
    return output;
  }

  public byte[] compressEndedOk(byte[] input) {
    Deflater comp = new Deflater(Deflater.BEST_COMPRESSION, true);
    try {
      comp.setInput(input);
      comp.finish();
      byte[] output = new byte[input.length + 64];
      while (!comp.finished()) {
        comp.deflate(output);
      }
      return output;
    } finally {
      comp.end();
    }
  }

  public byte[] decompressNotEndedOnExceptionBad(byte[] input) throws DataFormatException {
    Inflater decomp = new Inflater();
    decomp.setInput(input);
    byte[] output = new byte[1024];
    decomp.inflate(output);
    decomp.end();
    return output;
  }

  public byte[] decompressEndedOk(byte[] input) throws DataFormatException {
    Inflater decomp = new Inflater();
    try {
      decomp.setInput(input);
      byte[] output = new byte[1024];
      decomp.inflate(output);
      return output;
    } finally {
      decomp.end();
    }
  }

  public Deflater returnDeflaterOk() {
    return new Deflater();
  }

  // DeflaterOutputStream.close() only ends the deflater it created itself, not one passed to it.
  public void deflaterPassedToStreamNotEndedBad(OutputStream out) throws IOException {
    DeflaterOutputStream stream = new DeflaterOutputStream(out, new Deflater());
    stream.close();
  }

  public void deflaterPassedToStreamEndedOk(OutputStream out) throws IOException {
    Deflater comp = new Deflater();
    try {
      DeflaterOutputStream stream = new DeflaterOutputStream(out, comp);
      stream.close();
    } finally {
      comp.end();
    }
  }

  void NoResourceLeakWarningAfterCheckStateOk(File f, int x) throws IOException {
    InputStream stream = new FileInputStream(f);
    Preconditions.checkState(x > 0);
    stream.close();
  }

  static class RessourceInMap {
    final Map<String, InputStream> map;

    public RessourceInMap() {
      map = new HashMap();
    }

    public void allocateOk(List<String> filenames) throws IOException {
      for (String filename : filenames) map.put(filename, new FileInputStream(new File(filename)));
    }

    public void releaseAll() {
      for (InputStream is : map.values())
        try {
          is.close();
        } catch (IOException e) {

        }
    }
  }

  // to test reachability from a collection
  static class Obj {
    InputStream content;
  }

  static class RessourceInList {
    final List<Obj> list;

    public RessourceInList() {
      list = new ArrayList();
    }

    public void allocateOk(List<String> filenames) throws IOException {
      for (String filename : filenames) {
        Obj o = new Obj();
        o.content = new FileInputStream(new File(filename));
        list.add(o);
      }
    }

    public void releaseAll() {
      for (Obj o : list)
        try {
          o.content.close();
        } catch (IOException e) {

        }
    }
  }

  // interprocedural tests

  class MyResource {
    FileInputStream fis;

    public MyResource(FileInputStream fis) {
      this.fis = fis;
    };

    public native void unknownClose();

    public void indirectCallToUnknownClose() {
      unknownClose();
    }
  }

  public void callUnknownOk() throws FileNotFoundException {
    MyResource r;
    r = new MyResource(new FileInputStream("testing.txt"));
    r.unknownClose();
  }

  public void indirectCallUnknownOk() throws FileNotFoundException {
    MyResource r;
    r = new MyResource(new FileInputStream("testing.txt"));
    r.indirectCallToUnknownClose();
  }
  // DataInputStream and DataOutputStream typed reads and writes do not close the stream.
  // Left unknown, Pulse drops the stream as soon as one of them is called, so not closing it is
  // missed.

  public int dataInputStreamNotClosedAfterReadIntBad(InputStream in) throws IOException {
    DataInputStream din = new DataInputStream(in);
    return din.readInt();
  }

  public String dataInputStreamNotClosedAfterReadUTFBad(InputStream in) throws IOException {
    DataInputStream din = new DataInputStream(in);
    return din.readUTF();
  }

  public void dataInputStreamNotClosedOnReadFullyExceptionBad(InputStream in) {
    DataInputStream din;
    try {
      din = new DataInputStream(in);
      din.readFully(new byte[4]);
      din.close();
    } catch (IOException e) {
    }
  }

  public int dataInputStreamReadIntClosedOk(InputStream in) throws IOException {
    try (DataInputStream din = new DataInputStream(in)) {
      return din.readInt();
    }
  }

  public void dataOutputStreamNotClosedAfterWriteIntBad(OutputStream out) throws IOException {
    DataOutputStream dout = new DataOutputStream(out);
    dout.writeInt(1);
  }

  public void dataOutputStreamNotClosedAfterWriteUTFBad(OutputStream out) throws IOException {
    DataOutputStream dout = new DataOutputStream(out);
    dout.writeUTF("hello");
  }

  public void dataOutputStreamNotClosedOnWriteIntExceptionBad(OutputStream out) {
    DataOutputStream dout;
    try {
      dout = new DataOutputStream(out);
      dout.writeInt(1);
      dout.close();
    } catch (IOException e) {
    }
  }

  public void dataOutputStreamNotClosedAfterSizeBad(OutputStream out) throws IOException {
    DataOutputStream dout = new DataOutputStream(out);
    int written = dout.size();
  }

  public void dataOutputStreamWriteIntClosedOk(OutputStream out) throws IOException {
    try (DataOutputStream dout = new DataOutputStream(out)) {
      dout.writeInt(1);
      dout.writeUTF("hello");
    }
  }

  // Optional resource tests (issue #1951)

  // The FileInputStream wrapped by the Optional is never closed -> leak.
  public void optionalOfNotClosedBad(boolean b) throws IOException {
    Optional<FileInputStream> stream;
    if (b) {
      stream = Optional.of(new FileInputStream("file.txt"));
    }
  }

  // Retrieving the wrapped stream and closing it releases the resource.
  public void optionalOfClosedOk() throws IOException {
    Optional<FileInputStream> stream = Optional.of(new FileInputStream("file.txt"));
    stream.get().close();
  }

  public void optionalOfNullableNotClosedBad() throws IOException {
    Optional<FileInputStream> stream = Optional.ofNullable(new FileInputStream("file.txt"));
  }
}
