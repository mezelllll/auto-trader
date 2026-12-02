import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_ai/firebase_ai.dart';
import 'package:firebase_app_check/firebase_app_check.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import 'firebase_options.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  // Use debug providers during development and production providers in release builds.
  await FirebaseAppCheck.instance.activate(
    providerApple: kDebugMode
        ? const AppleDebugProvider()
        : const AppleDeviceCheckProvider(),
    providerAndroid: kDebugMode
        ? const AndroidDebugProvider()
        : const AndroidPlayIntegrityProvider(),
  );

  runApp(
    ChangeNotifierProvider(
      create: (_) => ItemListModel(),
      child: const AutoTraderApp(),
    ),
  );
}

class TradingStrategy {
  final int id;
  final String name;
  final String description;
  bool enabled;

  TradingStrategy({
    required this.id,
    required this.name,
    required this.description,
    this.enabled = false,
  });

  factory TradingStrategy.fromFirestore(
    String documentId,
    Map<String, dynamic> data,
  ) {
    return TradingStrategy(
      id: int.tryParse(documentId) ?? (data['id'] as num?)?.toInt() ?? 0,
      name: data['name'] as String? ?? 'Untitled strategy',
      description: data['description'] as String? ?? '',
      enabled: data['enabled'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'name': name,
    'description': description,
    'enabled': enabled,
    'updatedAt': FieldValue.serverTimestamp(),
  };
}

class ItemListModel extends ChangeNotifier {
  final List<TradingStrategy> _strategies = [];
  final List<String> _activityLog = [];

  StreamSubscription<User?>? _authSubscription;
  int _nextId = 1;
  int? _selectedStrategyId;
  bool isLoading = true;
  String? cloudError;

  ItemListModel() {
    _authSubscription = FirebaseAuth.instance.authStateChanges().listen((user) {
      if (user == null) {
        _strategies.clear();
        _activityLog.clear();
        isLoading = false;
        cloudError = null;
        notifyListeners();
      } else {
        loadCloudData();
      }
    });
  }

  CollectionReference<Map<String, dynamic>> _strategiesRef(String uid) =>
      FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .collection('strategies');

  CollectionReference<Map<String, dynamic>> _activityRef(String uid) =>
      FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .collection('activity');

  List<TradingStrategy> get strategies => List.unmodifiable(_strategies);
  List<String> get activityLog => List.unmodifiable(_activityLog);

  TradingStrategy? get selectedStrategy {
    for (final strategy in _strategies) {
      if (strategy.id == _selectedStrategyId) return strategy;
    }
    return null;
  }

  Future<void> loadCloudData() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    isLoading = true;
    cloudError = null;
    notifyListeners();

    try {
      final strategyCollection = _strategiesRef(user.uid);
      var strategySnapshot = await strategyCollection.get();

      // Create the initial documents for a new user's account.
      if (strategySnapshot.docs.isEmpty) {
        final defaults = [
          TradingStrategy(
            id: 1,
            name: 'Trend Following',
            description: 'Follows the general direction of market prices.',
          ),
          TradingStrategy(
            id: 2,
            name: 'Breakout',
            description: 'Monitors prices moving beyond key levels.',
          ),
          TradingStrategy(
            id: 3,
            name: 'Moving Average',
            description: 'Uses moving averages to study market momentum.',
          ),
        ];

        final batch = FirebaseFirestore.instance.batch();
        for (final strategy in defaults) {
          batch.set(
            strategyCollection.doc(strategy.id.toString()),
            strategy.toMap(),
          );
        }
        await batch.commit();
        strategySnapshot = await strategyCollection.get();
      }

      _strategies
        ..clear()
        ..addAll(
          strategySnapshot.docs.map(
            (doc) => TradingStrategy.fromFirestore(doc.id, doc.data()),
          ),
        );
      _strategies.sort((a, b) => a.id.compareTo(b.id));
      _nextId =
          _strategies.fold<int>(
            0,
            (largest, item) => item.id > largest ? item.id : largest,
          ) +
          1;

      final activitySnapshot = await _activityRef(user.uid)
          .orderBy('createdAt', descending: true)
          .limit(50)
          .get();
      _activityLog
        ..clear()
        ..addAll(
          activitySnapshot.docs
              .map((doc) => doc.data()['message'] as String? ?? '')
              .where((message) => message.isNotEmpty),
        );

      if (_activityLog.isEmpty) {
        await _recordActivity('Auto Trader cloud account initialized');
      }
    } catch (error) {
      cloudError = error.toString();
      debugPrint('Firestore load failed: $error');
    } finally {
      isLoading = false;
      notifyListeners();
    }
  }

  Future<void> _recordActivity(String message) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    _activityLog.insert(0, message);
    if (_activityLog.length > 50) _activityLog.removeLast();

    await _activityRef(user.uid)
        .add({'message': message, 'createdAt': FieldValue.serverTimestamp()});
  }

  Future<void> addStrategy({
    required String name,
    required String description,
  }) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) throw Exception('You must be signed in.');

    final strategy = TradingStrategy(
      id: _nextId,
      name: name,
      description: description,
    );

    await _strategiesRef(user.uid)
        .doc(strategy.id.toString())
        .set(strategy.toMap());

    _nextId++;
    _strategies.add(strategy);
    await _recordActivity('Added strategy: ${strategy.name}');
    notifyListeners();
  }

  void selectStrategy(int id) {
    _selectedStrategyId = id;
    notifyListeners();
  }

  Future<void> toggleStrategy(int id, bool enabled) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) throw Exception('You must be signed in.');

    final index = _strategies.indexWhere((item) => item.id == id);
    if (index == -1) return;

    final strategy = _strategies[index];
    final oldValue = strategy.enabled;
    strategy.enabled = enabled;
    notifyListeners();

    try {
      await _strategiesRef(user.uid).doc(id.toString()).update({
        'enabled': enabled,
        'updatedAt': FieldValue.serverTimestamp(),
      });
      await _recordActivity(
        '${strategy.name} ${enabled ? 'enabled' : 'disabled'}',
      );
      notifyListeners();
    } catch (error) {
      strategy.enabled = oldValue;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> removeStrategy(int id) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) throw Exception('You must be signed in.');

    final index = _strategies.indexWhere((item) => item.id == id);
    if (index == -1) return;

    final removed = _strategies[index];
    await _strategiesRef(user.uid).doc(id.toString()).delete();

    _strategies.removeAt(index);
    if (_selectedStrategyId == id) _selectedStrategyId = null;
    await _recordActivity('Removed strategy: ${removed.name}');
    notifyListeners();
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }
}

class AutoTraderApp extends StatelessWidget {
  const AutoTraderApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Auto Trader',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.green,
          brightness: Brightness.dark,
        ),
        scaffoldBackgroundColor: const Color(0xFF101410),
        useMaterial3: true,
      ),
      home: const AuthGate(),
    );
  }
}

class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: FirebaseAuth.instance.authStateChanges(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        if (snapshot.hasData) return const DashboardScreen();
        return const LoginScreen();
      },
    );
  }
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final emailController = TextEditingController();
  final passwordController = TextEditingController();
  bool isRegistering = false;
  bool isLoading = false;

  @override
  void dispose() {
    emailController.dispose();
    passwordController.dispose();
    super.dispose();
  }

  Future<void> authenticate() async {
    final email = emailController.text.trim();
    final password = passwordController.text.trim();

    if (email.isEmpty || password.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter your email and password.')),
      );
      return;
    }

    setState(() => isLoading = true);
    try {
      if (isRegistering) {
        await FirebaseAuth.instance.createUserWithEmailAndPassword(
          email: email,
          password: password,
        );
      } else {
        await FirebaseAuth.instance.signInWithEmailAndPassword(
          email: email,
          password: password,
        );
      }
    } on FirebaseAuthException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error.message ?? 'Authentication failed.')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Something went wrong: $error')));
      }
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.show_chart, size: 75, color: Colors.greenAccent),
              const SizedBox(height: 16),
              const Text(
                'AUTO TRADER',
                style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text(isRegistering ? 'Create your account' : 'Welcome back'),
              const SizedBox(height: 32),
              TextField(
                controller: emailController,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(
                  labelText: 'Email',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.email),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: passwordController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Password',
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.lock),
                ),
              ),
              const SizedBox(height: 24),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  onPressed: isLoading ? null : authenticate,
                  child: isLoading
                      ? const CircularProgressIndicator()
                      : Text(isRegistering ? 'Register' : 'Login'),
                ),
              ),
              TextButton(
                onPressed: () => setState(() => isRegistering = !isRegistering),
                child: Text(
                  isRegistering
                      ? 'Already have an account? Login'
                      : 'Need an account? Register',
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class DashboardScreen extends StatelessWidget {
  const DashboardScreen({super.key});

  void _open(BuildContext context, Widget screen) {
    Navigator.push(context, MaterialPageRoute(builder: (_) => screen));
  }

  @override
  Widget build(BuildContext context) {
    final model = context.watch<ItemListModel>();
    final strategies = model.strategies;

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'AUTO TRADER',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: [
          IconButton(
            tooltip: 'Trading Activity',
            icon: const Icon(Icons.history),
            onPressed: () => _open(context, const ActivityScreen()),
          ),
          IconButton(
            tooltip: 'Logout',
            icon: const Icon(Icons.logout),
            onPressed: () => FirebaseAuth.instance.signOut(),
          ),
        ],
      ),
      body: model.isLoading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: model.loadCloudData,
              child: ListView(
                padding: const EdgeInsets.only(bottom: 24),
                children: [
                  const Padding(
                    padding: EdgeInsets.all(20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Welcome back'),
                        SizedBox(height: 6),
                        Text(
                          'Your Trading Dashboard',
                          style: TextStyle(
                            fontSize: 25,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        SizedBox(height: 6),
                        Text(
                          'Manage and monitor your demo strategies.',
                          style: TextStyle(color: Colors.white60),
                        ),
                      ],
                    ),
                  ),
                  if (model.cloudError != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Card(
                        color: Colors.red.shade900,
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(
                            'Cloud data could not load:\n${model.cloudError}',
                          ),
                        ),
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Trading Strategies',
                          style: TextStyle(
                            fontSize: 19,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        TextButton.icon(
                          onPressed: () =>
                              _open(context, const AddStrategyScreen()),
                          icon: const Icon(Icons.add),
                          label: const Text('Add'),
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    height: 150,
                    child: strategies.isEmpty
                        ? const Center(child: Text('No strategies yet.'))
                        : ListView.builder(
                            scrollDirection: Axis.horizontal,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            itemCount: strategies.length,
                            itemBuilder: (context, index) {
                              final strategy = strategies[index];
                              return SizedBox(
                                width: 200,
                                child: Card(
                                  color: const Color(0xFF202920),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(12),
                                    onTap: () {
                                      context
                                          .read<ItemListModel>()
                                          .selectStrategy(strategy.id);
                                      _open(
                                        context,
                                        const StrategyDetailScreen(),
                                      );
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.all(14),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          const Icon(
                                            Icons.auto_graph,
                                            color: Colors.greenAccent,
                                          ),
                                          const SizedBox(height: 8),
                                          Row(
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  strategy.name,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                                ),
                                              ),
                                              IconButton(
                                                tooltip: 'Remove strategy',
                                                icon: const Icon(
                                                  Icons.delete_outline,
                                                  color: Colors.redAccent,
                                                ),
                                                onPressed: () async {
                                                  try {
                                                    await context
                                                        .read<ItemListModel>()
                                                        .removeStrategy(
                                                          strategy.id,
                                                        );
                                                  } catch (error) {
                                                    if (context.mounted) {
                                                      ScaffoldMessenger.of(
                                                        context,
                                                      ).showSnackBar(
                                                        SnackBar(
                                                          content: Text(
                                                            'Could not delete: $error',
                                                          ),
                                                        ),
                                                      );
                                                    }
                                                  }
                                                },
                                              ),
                                            ],
                                          ),
                                          Text(
                                            strategy.enabled
                                                ? 'Enabled'
                                                : 'Disabled',
                                            style: TextStyle(
                                              color: strategy.enabled
                                                  ? Colors.greenAccent
                                                  : Colors.white60,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                  const Padding(
                    padding: EdgeInsets.fromLTRB(20, 20, 20, 8),
                    child: Text(
                      'Market Watchlist',
                      style: TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const ListTile(
                    leading: CircleAvatar(child: Icon(Icons.show_chart)),
                    title: Text('NQ'),
                    subtitle: Text('Nasdaq Futures'),
                    trailing: Text('Demo'),
                  ),
                  const ListTile(
                    leading: CircleAvatar(child: Icon(Icons.show_chart)),
                    title: Text('ES'),
                    subtitle: Text('S&P 500 Futures'),
                    trailing: Text('Demo'),
                  ),
                  const ListTile(
                    leading: CircleAvatar(child: Icon(Icons.currency_bitcoin)),
                    title: Text('BTC'),
                    subtitle: Text('Bitcoin'),
                    trailing: Text('Demo'),
                  ),
                  const ListTile(
                    leading: CircleAvatar(child: Icon(Icons.monetization_on)),
                    title: Text('XAUUSD'),
                    subtitle: Text('Gold'),
                    trailing: Text('Demo'),
                  ),
                  const Divider(height: 28),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.cloud_download),
                          label: const Text('Market Updates'),
                          onPressed: () =>
                              _open(context, const MarketApiScreen()),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.auto_awesome),
                          label: const Text('AI Explainer'),
                          onPressed: () =>
                              _open(context, const AiExplainerScreen()),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.camera_alt),
                          label: const Text('Camera'),
                          onPressed: () => _open(context, const CameraScreen()),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _open(context, const AddStrategyScreen()),
        icon: const Icon(Icons.add),
        label: const Text('Add Strategy'),
      ),
    );
  }
}

class AddStrategyScreen extends StatefulWidget {
  const AddStrategyScreen({super.key});

  @override
  State<AddStrategyScreen> createState() => _AddStrategyScreenState();
}

class _AddStrategyScreenState extends State<AddStrategyScreen> {
  final nameController = TextEditingController();
  final descriptionController = TextEditingController();
  bool isSaving = false;

  @override
  void dispose() {
    nameController.dispose();
    descriptionController.dispose();
    super.dispose();
  }

  Future<void> saveStrategy() async {
    final name = nameController.text.trim();
    final description = descriptionController.text.trim();

    if (name.isEmpty || description.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a name and description.')),
      );
      return;
    }

    setState(() => isSaving = true);
    try {
      await context.read<ItemListModel>().addStrategy(
        name: name,
        description: description,
      );
      if (mounted) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Firestore save failed: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Add Strategy')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            TextField(
              controller: nameController,
              decoration: const InputDecoration(
                labelText: 'Strategy name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: descriptionController,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'Description',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: isSaving ? null : saveStrategy,
                icon: const Icon(Icons.save),
                label: Text(isSaving ? 'Saving...' : 'Save Strategy'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class StrategyDetailScreen extends StatelessWidget {
  const StrategyDetailScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final model = context.watch<ItemListModel>();
    final strategy = model.selectedStrategy;

    if (strategy == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Strategy Details')),
        body: const Center(child: Text('Strategy not found.')),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Strategy Details')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(Icons.auto_graph, size: 55, color: Colors.greenAccent),
            const SizedBox(height: 20),
            Text(
              strategy.name,
              style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            Text(strategy.description, style: const TextStyle(fontSize: 16)),
            const SizedBox(height: 24),
            SwitchListTile(
              title: const Text('Enable strategy'),
              subtitle: Text(strategy.enabled ? 'Enabled' : 'Disabled'),
              value: strategy.enabled,
              onChanged: (value) async {
                try {
                  await context.read<ItemListModel>().toggleStrategy(
                    strategy.id,
                    value,
                  );
                } catch (error) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Could not update: $error')),
                    );
                  }
                }
              },
            ),
            const SizedBox(height: 12),
            const Text(
              'Demo only. This does not place real trades.',
              style: TextStyle(color: Colors.white60),
            ),
          ],
        ),
      ),
    );
  }
}

class ActivityScreen extends StatelessWidget {
  const ActivityScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final activities = context.watch<ItemListModel>().activityLog;
    return Scaffold(
      appBar: AppBar(title: const Text('Trading Activity')),
      body: activities.isEmpty
          ? const Center(child: Text('No activity yet.'))
          : ListView.builder(
              itemCount: activities.length,
              itemBuilder: (context, index) => ListTile(
                leading: const Icon(
                  Icons.receipt_long,
                  color: Colors.greenAccent,
                ),
                title: Text(activities[index]),
              ),
            ),
    );
  }
}

class MarketPost {
  final int id;
  final String title;
  final String body;

  const MarketPost({required this.id, required this.title, required this.body});

  factory MarketPost.fromJson(Map<String, dynamic> json) => MarketPost(
    id: json['id'] as int,
    title: json['title'] as String,
    body: json['body'] as String,
  );
}

Future<List<MarketPost>> fetchMarketPosts() async {
  final response = await http
      .get(Uri.parse('https://jsonplaceholder.typicode.com/posts?_limit=10'))
      .timeout(const Duration(seconds: 15));

  if (response.statusCode != 200) {
    throw Exception('The server returned status ${response.statusCode}.');
  }

  final List<dynamic> jsonList = jsonDecode(response.body);
  return jsonList
      .map((item) => MarketPost.fromJson(item as Map<String, dynamic>))
      .toList();
}

class MarketApiScreen extends StatefulWidget {
  const MarketApiScreen({super.key});

  @override
  State<MarketApiScreen> createState() => _MarketApiScreenState();
}

class _MarketApiScreenState extends State<MarketApiScreen> {
  late Future<List<MarketPost>> _postsFuture;

  @override
  void initState() {
    super.initState();
    _postsFuture = fetchMarketPosts();
  }

  Future<void> _refreshPosts() async {
    final future = fetchMarketPosts();
    setState(() => _postsFuture = future);
    try {
      await future;
    } catch (_) {
      // FutureBuilder displays the error state.
    }
  }

  void _tryAgain() => setState(() => _postsFuture = fetchMarketPosts());

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Market Updates')),
      body: FutureBuilder<List<MarketPost>>(
        future: _postsFuture,
        builder: (context, snapshot) => RefreshIndicator(
          onRefresh: _refreshPosts,
          child: Builder(
            builder: (context) {
              if (snapshot.connectionState == ConnectionState.waiting) {
                return ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  children: const [
                    SizedBox(height: 140),
                    Center(child: CircularProgressIndicator()),
                    SizedBox(height: 16),
                    Center(child: Text('Loading market updates...')),
                  ],
                );
              }
              if (snapshot.hasError) {
                return ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  children: [
                    const SizedBox(height: 120),
                    const Icon(Icons.cloud_off, size: 48),
                    const SizedBox(height: 16),
                    const Center(
                      child: Text(
                        'Could not load updates. Check your connection.',
                      ),
                    ),
                    Center(
                      child: TextButton.icon(
                        onPressed: _tryAgain,
                        icon: const Icon(Icons.refresh),
                        label: const Text('Try again'),
                      ),
                    ),
                  ],
                );
              }

              final posts = snapshot.data ?? [];
              if (posts.isEmpty) {
                return ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  children: const [
                    SizedBox(height: 140),
                    Center(child: Text('No updates available right now.')),
                  ],
                );
              }

              return ListView.builder(
                physics: const AlwaysScrollableScrollPhysics(),
                itemCount: posts.length,
                itemBuilder: (context, index) {
                  final post = posts[index];
                  return Card(
                    margin: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    child: ListTile(
                      leading: CircleAvatar(child: Text('${post.id}')),
                      title: Text(
                        post.title,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(post.body),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }
}

class AiExplainerScreen extends StatefulWidget {
  const AiExplainerScreen({super.key});

  @override
  State<AiExplainerScreen> createState() => _AiExplainerScreenState();
}

class _AiExplainerScreenState extends State<AiExplainerScreen> {
  final codeController = TextEditingController();
  bool isLoading = false;
  String? explanation;
  String? errorMessage;

  @override
  void dispose() {
    codeController.dispose();
    super.dispose();
  }

  Future<void> explainCode() async {
    final code = codeController.text.trim();
    if (code.isEmpty) {
      setState(() {
        errorMessage = 'Enter some code first.';
        explanation = null;
      });
      return;
    }
    if (code.length > 500) {
      setState(() {
        errorMessage = 'Please keep your code to 500 characters or fewer.';
        explanation = null;
      });
      return;
    }

    setState(() {
      isLoading = true;
      errorMessage = null;
      explanation = null;
    });

    try {
      final model = FirebaseAI.googleAI().generativeModel(
        model: 'gemini-3.5-flash',
        systemInstruction: Content.system(
          'You are a beginner-friendly programming tutor. Explain the '
          'provided Dart or Flutter code in simple language. Describe what '
          'it does and explain important lines. Do not claim code is safe '
          'or correct unless you can support that conclusion.',
        ),
      );
      final response = await model.generateContent([Content.text(code)]);
      if (!mounted) return;
      setState(() {
        explanation = response.text ?? 'The AI did not return any text.';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        errorMessage = 'Could not generate an explanation: $error';
      });
    } finally {
      if (mounted) setState(() => isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('AI Code Explainer')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            'Paste a short Dart or Flutter code example. The AI will explain '
            'what it does in beginner-friendly language.',
          ),
          const SizedBox(height: 16),
          TextField(
            controller: codeController,
            maxLength: 500,
            maxLines: 8,
            decoration: const InputDecoration(
              labelText: 'Code (500 characters maximum)',
              alignLabelWithHint: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: isLoading ? null : explainCode,
              icon: const Icon(Icons.auto_awesome),
              label: Text(isLoading ? 'Explaining...' : 'Explain Code'),
            ),
          ),
          if (isLoading) ...[
            const SizedBox(height: 20),
            const Center(child: CircularProgressIndicator()),
          ],
          if (errorMessage != null) ...[
            const SizedBox(height: 20),
            Text(
              errorMessage!,
              style: const TextStyle(color: Colors.redAccent),
            ),
          ],
          if (explanation != null) ...[
            const SizedBox(height: 20),
            const Text(
              'Explanation',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: SelectableText(explanation!),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'AI-generated, may contain mistakes.',
              style: TextStyle(
                color: Colors.white60,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class CameraScreen extends StatefulWidget {
  const CameraScreen({super.key});

  @override
  State<CameraScreen> createState() => _CameraScreenState();
}

class _CameraScreenState extends State<CameraScreen> {
  final ImagePicker picker = ImagePicker();
  XFile? capturedImage;
  bool isTakingPicture = false;
  String? cameraError;

  Future<void> takePicture() async {
    setState(() {
      isTakingPicture = true;
      cameraError = null;
    });

    try {
      final image = await picker.pickImage(
        source: ImageSource.camera,
        imageQuality: 85,
      );
      if (!mounted) return;
      if (image != null) setState(() => capturedImage = image);
    } catch (error) {
      if (mounted) setState(() => cameraError = error.toString());
    } finally {
      if (mounted) setState(() => isTakingPicture = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Camera')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: capturedImage == null
                    ? const Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.camera_alt,
                            size: 80,
                            color: Colors.white54,
                          ),
                          SizedBox(height: 12),
                          Text('Take a photo using your device camera.'),
                        ],
                      )
                    : ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: Image.file(
                          File(capturedImage!.path),
                          fit: BoxFit.contain,
                          errorBuilder: (_, __, ___) => const Text(
                            'Photo captured: preview unavailable.',
                          ),
                        ),
                      ),
              ),
            ),
            if (capturedImage != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Text('Photo: ${capturedImage!.name}'),
              ),
            if (cameraError != null)
              Text(
                cameraError!,
                style: const TextStyle(color: Colors.redAccent),
              ),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: isTakingPicture ? null : takePicture,
                icon: const Icon(Icons.camera_alt),
                label: Text(
                  isTakingPicture ? 'Opening camera...' : 'Take Photo',
                ),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Photos are kept on this device and are not uploaded to Firestore.',
              style: TextStyle(color: Colors.white60),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
